#
# Ratings Light
# (c) 2020 AF
# Licensed under the GPLv3 - see LICENSE file
#

package Plugins::RatingsLight::Plugin;

use strict;
use warnings;
use utf8;

use base qw(Slim::Plugin::Base);
use Digest::MD5 qw(md5_hex);
use File::Basename;
use File::Copy qw(move);
use File::Spec::Functions qw(:ALL);
use File::stat;
use FindBin qw($Bin);
use POSIX qw(strftime floor);
use Scalar::Util qw(blessed);
use Slim::Control::Request;
use Slim::Player::Client;
use Slim::Player::Source;
use Slim::Schema;
use Slim::Utils::DateTime;
use Slim::Utils::Log;
use Slim::Utils::Prefs;
use Slim::Utils::Scanner::API;
use Slim::Utils::Strings qw(string);
use Slim::Utils::Text;
use Time::HiRes qw(time);
use XML::Parser;
use Unicode::Normalize;

use Plugins::RatingsLight::Common ':all';
use Plugins::RatingsLight::Importer;

my $log = Slim::Utils::Log->addLogCategory({
	'category' => 'plugin.ratingslight',
	'defaultLevel' => 'ERROR',
	'description' => 'PLUGIN_RATINGSLIGHT',
});
my $prefs = preferences('plugin.ratingslight');
my $serverPrefs = preferences('server');

my (%restoreitem, %restoredLastRated, $currentKey, $inTrack, $inValue, $backupFH, $backupParser, $backupParserNB);
my ($restorestarted, $restoreTotalCount, $restoreProcessedCount, $restoreDone, $opened);
my ($restoreCount, $restoreErrors, $unidentifiableCount, $unmatchedCount, $backupSourceOS, $backupSourceCodepage, $preferCodepageFirst) = (0, 0, 0, 0, undef, undef, 0);
my @unmatchedTrackURLs;
my %vlSignatures;
my %validObjectTypes = map {$_ => 1} ('artist', 'album', 'genre', 'year', 'decade', 'playlist', 'composer', 'artistcomposer');
my %nonTrackContentTypes = map {$_ => 1} qw(ssp cpl src dir); # content types of non-playable rows in the tracks table
my $sourceVLfingerprint = '';
my $syncRetries = 0;
our $syncRunning = 0;
my ($material_enabled, $debugVerbose);

sub initPlugin {
	my $class = shift;

	initPrefs();
	initIR();

	Slim::Control::Request::addDispatch(['ratingslight', 'setrating', '_trackid', '_rating', '_incremental'], [1, 0, 1, \&setRating]);
	Slim::Control::Request::addDispatch(['ratingslight', 'setratingpercent', '_trackid', '_rating', '_incremental'], [1, 0, 1, \&setRating]);
	Slim::Control::Request::addDispatch(['ratingslight', 'setratingpercentnoclient', '_trackid', '_rating', '_incremental'], [0, 0, 1, \&setRating]);
	Slim::Control::Request::addDispatch(['ratingslight', 'getrating', '_trackid'], [0, 1, 0, \&getRating]);
	Slim::Control::Request::addDispatch(['ratingslight', 'ratealbumoptions', '_albumid'], [1, 1, 1, \&rateAlbumTracksOptions_jive]);
	Slim::Control::Request::addDispatch(['ratingslight', 'ratingmenu', '_trackid', '_isalbum', '_unratedonly'], [0, 1, 1, \&getRatingMenu]);
	Slim::Control::Request::addDispatch(['ratingslight', 'ratealbum', '_albumid', '_rating', '_unratedonly'], [0, 1, 1, \&_rateAlbumTracks]);
	Slim::Control::Request::addDispatch(['ratingslight', 'ratedtracksmenu'], [0, 1, 1, \&getRatedTracksMenu]);
	Slim::Control::Request::addDispatch(['ratingslight', 'ratedtracks'], [0, 1, 1, \&getRatedTracksAPI]);
	Slim::Control::Request::addDispatch(['ratingslight', 'actionsmenu'], [0, 1, 1, \&getActionsMenu]);
	Slim::Control::Request::addDispatch(['ratingslight', 'changedrating', '_url', '_trackid', '_rating', '_ratingpercent', '_urlmd5'], [0, 0, 0, undef]);
	Slim::Control::Request::addDispatch(['ratingslightchangedratingupdate'], [0, 1, 0, undef]);

	Slim::Control::Request::subscribe(\&setTaskTimer, [['rescan'],['done']]);
	Slim::Control::Request::subscribe(\&libraryChangedCB, [['library'], ['changed']]);

	Slim::Web::HTTP::CSRF->protectCommand('ratingslight');

	addTitleFormat('RL_RATING_STARS');
	Slim::Music::TitleFormatter::addFormat('RL_RATING_STARS',\&getTitleFormat_Rating, 1);

	addTitleFormat('RL_RATING_STARS_APPENDED');
	Slim::Music::TitleFormatter::addFormat('RL_RATING_STARS_APPENDED',\&getTitleFormat_Rating_AppendedStars, 1);

	if (main::WEBUI) {
		require Plugins::RatingsLight::Settings::Basic;
		require Plugins::RatingsLight::Settings::BackupRestore;
		require Plugins::RatingsLight::Settings::Import;
		require Plugins::RatingsLight::Settings::Export;
		require Plugins::RatingsLight::Settings::Menus;
		require Plugins::RatingsLight::Settings::DSTM;
		Plugins::RatingsLight::Settings::Basic->new($class);
		Plugins::RatingsLight::Settings::BackupRestore->new($class);
		Plugins::RatingsLight::Settings::Import->new($class);
		Plugins::RatingsLight::Settings::Export->new($class);
		Plugins::RatingsLight::Settings::Menus->new($class);
		Plugins::RatingsLight::Settings::DSTM->new($class);

		Slim::Web::Pages->addPageFunction('showratedtrackslist.html', \&handleRatedWebTrackList);
		Slim::Web::Pages->addPageFunction('ratealbumtracksselect', \&rateAlbumTracks_web);
		Slim::Web::Pages->addPageFunction('ratealbumtracksoptions.html', \&rateAlbumTracks_web);
	}

	regTrackInfoHandlerRating();

	initExportBaseFilePathMatrix();
	$class->SUPER::initPlugin(@_);
}

sub postinitPlugin {
	if (Slim::Schema::hasLibrary() && !Slim::Music::Import->stillScanning) {
		delayedTasks();
	}

	regContextMenuItems();

	if (Slim::Utils::PluginManager->isEnabled('Slim::Plugin::DontStopTheMusic::Plugin')) {
		require Plugins::RatingsLight::DontStopTheMusic;
		Plugins::RatingsLight::DontStopTheMusic->init();
	}

	$material_enabled = Slim::Utils::PluginManager->isEnabled('Plugins::MaterialSkin::Plugin');
	main::DEBUGLOG && $log->is_debug && $log->debug('Plugin "Material Skin" is enabled') if $material_enabled;
}

sub initPrefs {
	$prefs->init({
		rlparentfolderpath => Slim::Utils::OSDetect::dirsFor('prefs'),
		topratedminrating => 60,
		prescanbackup => 1,
		irmappinglogless => 1,
		playlistimport_maxtracks => 1000,
		filetagtype => 1,
		rating_keyword_prefix => '',
		rating_keyword_suffix => '',
		backuptime => '05:28',
		backup_lastday => '',
		backupsdaystokeep => 30,
		backupfilesmin => 20,
		selectiverestore => 0,
		showratedtracksmenus => 0,
		displayratingchar => 0,
		recentlymaxcount => 30,
		ratedtrackslimit => 100,
		dstm_minTrackDuration => 90,
		dstm_percentagerated => 30,
		dstm_percentagetoprated => 30,
		dstm_num_seedtracks => 10,
		dstm_playedtrackstokeep => 5,
		dstm_batchsizenewtracks => 20,
		postscanscheduledelay => 10,
		browsemenus_artists => 1,
		browsemenus_albums => 1,
		browsemenus_genres => 1,
		browsemenus_tracks => 1,
		displayratinghistory => 1
	});

	createRLfolder();

	$prefs->setValidate(sub {
		return if (!$_[1] || !(-d $_[1]) || (main::ISWINDOWS && !(-d Win32::GetANSIPathName($_[1]))) || !(-d Slim::Utils::Unicode::encode_locale($_[1])));
		my $rlFolderPath = catdir($_[1], 'RatingsLight');
		eval {
			mkdir($rlFolderPath, 0755) unless (-d $rlFolderPath);
		} or do {
			$log->error("Could not create RatingsLight folder in parent folder '$_[1]'! Please make sure that LMS has read/write permissions (755) for the parent folder.");
			return;
		};
		$prefs->set('rlfolderpath', $rlFolderPath);
		return 1;
	}, 'rlparentfolderpath');

	$prefs->set('ratethisplaylistid', '');
	$prefs->set('ratethisplaylistrating', '');
	$prefs->set('exportVL_id', '');
	$prefs->set('status_exportingtoplaylistfiles', 0);
	$prefs->set('status_importingfromcommenttags', 0);
	$prefs->set('status_importingfromBPMtags', 0);
	$prefs->set('status_batchratingplaylisttracks', 0);
	$prefs->set('status_backuprestore', '0'); # 0 = idle, 1 = backup in progress, 2 = restore in progress
	$prefs->set('backuprestoreprogresspercentage', '0');
	$prefs->set('backuprestoreresult', '0'); # 0 = no result, 1 = backup success, 2 = backup error, 3 = restore success, 4 = restore error
	$prefs->set('status_clearingallratings', 0);
	$prefs->set('status_adjustingratings', 0);
	$prefs->set('isTSlegacyBackupFile', 0);

	$prefs->setValidate({
		validator => sub {
			return if $_[1] =~ m|[^a-zA-Z]|;
			return if $_[1] =~ m|[a-zA-Z]{31,}|;
			return 1;
		}
	}, 'rating_keyword_prefix');
	$prefs->setValidate({
		validator => sub {
			return if $_[1] =~ m|[^a-zA-Z]|;
			return if $_[1] =~ m|[a-zA-Z]{31,}|;
			return 1;
		}
	}, 'rating_keyword_suffix');
	$prefs->setValidate({
		validator => sub {
			return if $_[1] =~ m|[^a-zA-Z0-9]|;
			return if $_[1] =~ m|[a-zA-Z0-9]{10,}|;
			return 1;
		}
	}, 'exportextension');
	$prefs->setValidate({
		validator => sub {
			return if $_[1] =~ m|[^a-zA-Z0-9,]|;
			return 1;
		}
	}, 'exportextensionexceptions');

	$prefs->setValidate({'validator' => 'intlimit', 'low' => 1, 'high' => 5000}, 'playlistimport_maxtracks');
	$prefs->setValidate({'validator' => \&isTimeOrEmpty}, 'backuptime');
	$prefs->setValidate({'validator' => 'intlimit', 'low' => 1, 'high' => 365}, 'backupsdaystokeep');
	$prefs->setValidate({'validator' => 'intlimit', 'low' => 1, 'high' => 100}, 'backupfilesmin');
	$prefs->setValidate({'validator' => 'intlimit', 'low' => 2, 'high' => 200}, 'recentlymaxcount');
	$prefs->setValidate({'validator' => 'intlimit', 'low' => 5, 'high' => 200}, 'ratedtrackslimit');
	$prefs->setValidate({'validator' => 'intlimit', 'low' => 0, 'high' => 1800}, 'dstm_minTrackDuration');
	$prefs->setValidate({'validator' => 'intlimit', 'low' => 0, 'high' => 100}, 'dstm_percentagerated');
	$prefs->setValidate({'validator' => 'intlimit', 'low' => 0, 'high' => 100}, 'dstm_percentagetoprated');
	$prefs->setValidate({'validator' => 'intlimit', 'low' => 1, 'high' => 20}, 'dstm_num_seedtracks');
	$prefs->setValidate({'validator' => 'intlimit', 'low' => 1, 'high' => 200}, 'dstm_playedtrackstokeep');
	$prefs->setValidate({'validator' => 'intlimit', 'low' => 5, 'high' => 50}, 'dstm_batchsizenewtracks');
	$prefs->setValidate(sub {
		my $val = $_[1];
		return 1 if !$val || $val eq ''; # empty is ok
		return 1 if -d $val; # directory is ok (filepicker default)
		return 1 if -f $val && $val =~ /\.xml$/i; # xml file is ok
		return 0;
	}, 'restorefile');


	$prefs->setChange(\&Plugins::RatingsLight::Importer::toggleUseImporter, 'autoscan');
	$prefs->setChange(\&initVLibsTimer, 'browsemenus_sourceVL_id', 'showratedtracksmenus', 'topratedminrating');
	$prefs->setChange(\&initVLmenusTimer, 'browsemenus_artists', 'browsemenus_albums', 'browsemenus_genres', 'browsemenus_tracks');
	$prefs->setChange(\&initIR, 'enableIRremotebuttons');
	$prefs->setChange(sub {
			Slim::Music::Info::clearFormatDisplayCache();
			refreshTitleFormats();
		}, 'displayratingchar');
	$prefs->setChange(sub {regTrackInfoHandlerRating(1);}, 'ratingcontextmenupos');
	$prefs->setChange(sub {
			main::DEBUGLOG && $log->is_debug && $log->debug('Pref for scheduled backups changed. Resetting or killing timer.');
			backupScheduler();
		}, 'scheduledbackups', 'backuptime');
	$debugVerbose = $prefs->get('debugverbose');
	$prefs->setChange(sub {
			$debugVerbose = $prefs->get('debugverbose');
		}, 'debugverbose');
}


## set ratings

sub setRating {
	my $request = shift;
	main::DEBUGLOG && $log->is_debug && $log->debug('request params = '.Data::Dump::dump($request->getParamsCopy()));
	if (Slim::Music::Import->stillScanning) {
		main::DEBUGLOG && $log->is_debug && $log->debug('Access to rating values blocked until library scan is completed');
		scanBlockedMessage($request->client());
		$request->addResult('scanning', 1);
		$request->setStatusDone();
		return;
	}

	my $isNoClientCommand = $request->isCommand([['ratingslight'],['setratingpercentnoclient']]);
	if ($request->isNotCommand([['ratingslight'],['setrating']]) && $request->isNotCommand([['ratingslight'],['setratingpercent']]) && !$isNoClientCommand) {
		$request->setStatusBadDispatch();
		$log->warn('incorrect command');
		return;
	}

	my $client = $request->client();
	if (!defined($client) && !$isNoClientCommand) {
		$request->setStatusNeedsClient();
		return;
	}

	my $ratingScale;
	if ($request->isCommand([['ratingslight'],['setratingpercent']]) || $isNoClientCommand) {
		$ratingScale = "percent";
	}

	my $trackID = $request->getParam('_trackid');
	if (defined($trackID) && $trackID =~ /^track_id:(.*)$/) {
		$trackID = $1;
	} elsif (!defined($trackID)) {
		$log->error("Can't set rating. No (valid) track ID found. Provided track ID was ".Data::Dump::dump($trackID));
		return;
	}

	my $rating = $request->getParam('_rating');
	if (defined($rating) && $rating =~ /^rating:(.*)$/) {
		$rating = ratingValidator($1, $ratingScale);
	} elsif (defined($rating)) {
		$rating = ratingValidator($rating, $ratingScale);
	} else {
		$log->error("Can't set rating. No (valid) rating value found.");
		return;
	}
	return if !defined($rating);

	my $incremental = $request->getParam('_incremental');
	if (defined($incremental) && $incremental =~ /^incremental:(.*)$/) {
		$incremental = $1;
	}

	if ($trackID eq '' || $rating eq '') {
		$request->setStatusBadParams();
		return;
	}

	my $track = Slim::Schema->resultset('Track')->find($trackID);
	if (!$track) {
		$log->error("Can't set rating. Track not found for ID: $trackID");
		$request->setStatusBadParams();
		return;
	}
	my $trackURL = $track->url;
	my $trackURLmd5 = $track->urlmd5;

	# check if remote track is part of online library
	if ((Slim::Music::Info::isRemoteURL($trackURL) == 1) && (!defined($track->extid))) {
		$log->warn("Can't set rating. Track is remote but not part of LMS library. Track URL: ".$trackURL);
		return;
	}

	return if _isNonTrackRow($track);

	# check for dead/moved local tracks
	if ((Slim::Music::Info::isRemoteURL($trackURL) != 1) && (!defined($track->filesize))) {
		$log->error("Can't set rating. Track dead or moved? Track URL: ".$trackURL);
		return;
	}

	my $rating100ScaleValue = 0;

	if (defined($incremental) && (($incremental eq '+') || ($incremental eq '-'))) {
		my $currentrating = getRatingFromDB($track, 1);
		if (!defined $currentrating) {
			$currentrating = 0;
		}
		if ($incremental eq '+') {
			if (!defined($ratingScale)) {
				$rating100ScaleValue = $currentrating + int($rating * 20);
			} else {
				$rating100ScaleValue = $currentrating + int($rating);
			}
		} elsif ($incremental eq '-') {
			if (!defined($ratingScale)) {
				$rating100ScaleValue = $currentrating - int($rating * 20);
			} else {
				$rating100ScaleValue = $currentrating - int($rating);
			}
		}
	} else {
		if (!defined($ratingScale)) {
			$rating100ScaleValue = int($rating * 20);
		} else {
			$rating100ScaleValue = $rating;
		}
	}

	$rating100ScaleValue = adjustRating($rating100ScaleValue, 1);
	writeRatingToDB($trackID, $trackURL, $trackURLmd5, $track, $rating100ScaleValue);

	Slim::Control::Request::notifyFromArray($client, ['ratingslight', 'changedrating', $trackURL, $trackID, $rating100ScaleValue/20, $rating100ScaleValue, $trackURLmd5]);
	Slim::Control::Request::notifyFromArray(undef, ['ratingslightchangedratingupdate', $trackURL, $trackID, $rating100ScaleValue/20, $rating100ScaleValue, $trackURLmd5]);

	$request->addResult('rating', $rating100ScaleValue/20);
	$request->addResult('ratingpercentage', $rating100ScaleValue);
	$request->setStatusDone();
	refreshAll();
}

sub scanBlockedMessage {
	my $client = shift;
	return unless $client;
	my $message = string('PLUGIN_RATINGSLIGHT_BLOCKED');
	if (Slim::Buttons::Common::mode($client) !~ /^SCREENSAVER./) {
		$client->showBriefly({'line' => [string('PLUGIN_RATINGSLIGHT'), $message]}, 3);
	}
	if ($material_enabled) {
		Slim::Control::Request::executeRequest(undef, ['material-skin', 'send-notif', 'type:info', 'msg:'.$message, 'client:'.$client->id, 'timeout:3']);
	}
}

sub VFD_deviceRating {
	my ($client, $callback, $params, $trackID, $trackURL, $track, $rating100ScaleValue) = @_;
	main::DEBUGLOG && $log->is_debug && $log->debug('trackID = '.$trackID.' ## trackURL = '.$trackURL.' ## rating = '.$rating100ScaleValue.' ## callback = '.Data::Dump::dump($callback));

	if (Slim::Music::Import->stillScanning) {
		if ($callback) {
			$callback->([{type => 'text', name => string('PLUGIN_RATINGSLIGHT_BLOCKED'), showBriefly => 1, popback => 3}]);
		} else {
			scanBlockedMessage($client);
		}
		return;
	}

	$track = Slim::Schema->resultset('Track')->find($trackID) if (!$track && defined($trackID));
	$track = Slim::Schema->rs('Track')->objectForUrl($trackURL) if (!$track && defined($trackURL));

	# check if remote track is part of online library
	if ((Slim::Music::Info::isRemoteURL($track->url) == 1) && (!defined($track->extid))) {
		main::DEBUGLOG && $log->is_debug && $log->debug('Track is remote but not part of LMS library. Track URL: '.$track->url);
		return;
	}

	return if _isNonTrackRow($track);

	# check for dead/moved local tracks
	if ((Slim::Music::Info::isRemoteURL($track->url) != 1) && (!defined($track->filesize))) {
		main::DEBUGLOG && $log->is_debug && $log->debug('Track dead or moved??? Track URL: '.$track->url);
		return;
	}

	my $trackURLmd5 = $track->urlmd5;

	writeRatingToDB($trackID, $trackURL, $trackURLmd5, $track, $rating100ScaleValue);

	my $cbtext = string('PLUGIN_RATINGSLIGHT_RATING').' '.(getRatingTextLine($rating100ScaleValue));
	if ($callback) {
		$callback->([{
			type => 'text',
			name => $cbtext,
			showBriefly => 1, popback => 3,
			favorites => 0, refresh => 1
		}]);
	} else {
		$client->showBriefly({
			'line' => [string('PLUGIN_RATINGSLIGHT_TRACK_RATED'), $cbtext]
		}, 3);
	}
	Slim::Control::Request::notifyFromArray($client, ['ratingslight', 'changedrating', $trackURL, $trackID, $rating100ScaleValue/20, $rating100ScaleValue, $trackURLmd5]);
	Slim::Control::Request::notifyFromArray(undef, ['ratingslightchangedratingupdate', $trackURL, $trackID, $rating100ScaleValue/20, $rating100ScaleValue, $trackURLmd5]);
	refreshAll();
}


## rate album tracks

sub rateAlbumContextMenu {
	my ($client, $url, $obj, $remoteMeta, $tags, $filter) = @_;
	$tags ||= {};

	if (Slim::Music::Import->stillScanning) {
		main::DEBUGLOG && $log->is_debug && $log->debug('Not available until library scan is completed');
		return;
	}
	return if defined($filter->{'work_id'}); # no context menu for works


	my $albumID = $obj->id;
	my $albumName = $obj->name;
	$albumName = trimStringLength($albumName, 70);
	main::DEBUGLOG && $log->is_debug && $log->debug('album id = '.$albumID.' ## objectName = '.Data::Dump::dump($albumName));

	if ($tags->{menuMode}) {
		return {
			type => 'redirect',
			name => string('PLUGIN_RATINGSLIGHT_RATEALBUM'),
			jive => {
				actions => {
					go => {
						player => 0,
						cmd => ['ratingslight', 'ratealbumoptions', $albumID, $albumName],
					},
				}
			},
			favorites => 0,
		};
	} else {
		if (!$client) {
			$log->warn('Client required. Can\'t proceed.');
			return;
		}
		return {
			type => 'redirect',
			name => string('PLUGIN_RATINGSLIGHT_RATEALBUM'),
			favorites => 0,
			web => {
				url => 'plugins/RatingsLight/html/ratealbumtracksselect?albumid='.$albumID.'&albumname='.$albumName
			},
		};
	}
}

sub rateAlbumTracks_web {
	my ($client, $params, $callback, $httpClient, $response) = @_;

	my $usehalfstarratings = $prefs->get('usehalfstarratings');
	$params->{'squeezebox_server_jsondatareq'} = '/jsonrpc.js';

	my $albumID = $params->{albumid};
	main::DEBUGLOG && $log->is_debug && $log->debug('albumID = '.$albumID);

	my @ratingValues = $usehalfstarratings ? qw(100 90 80 70 60 50 40 30 20 10 0) : qw(100 80 60 40 20 0);
	$params->{'ratingvalues'} = \@ratingValues;

	my $ratingStrings = {};
	foreach my $rating100ScaleValue (@ratingValues) {
		$ratingStrings->{$rating100ScaleValue} = getRatingTextLine($rating100ScaleValue);
	}
	$params->{'ratingstrings'} = $ratingStrings;

	# get album tracks
	my $album = Slim::Schema->resultset('Album')->single({'id' => $albumID});
	my $albumName = $album->title;
	my @albumTracks = $album->tracks;
	my @albumtracks_webpage = ();
	my $unratedTrackCount = 0;

	if (scalar @albumTracks > 0) {
		foreach my $albumtrack (@albumTracks) {
			my $track_id = $albumtrack->id;
			my $rating = getRatingFromDB($albumtrack) || 0;
			$unratedTrackCount++ if !$rating;
			my $tracktitle = trimStringLength($albumtrack->title, 70);
			my $artworkID = $albumtrack->album->artwork;
			my $artistname = trimStringLength($albumtrack->artist->name, 80);
			my $artistID = $albumtrack->artist->id;

			push (@albumtracks_webpage, {trackid => $track_id, tracktitle => $tracktitle, artistname => $artistname, artistID => $artistID, artworkid => $artworkID, rating => $rating});
		}
	}
	$params->{'usehalfstars'} = $usehalfstarratings;
	$params->{'albumname'} = $albumName;
	$params->{'trackcount'} = scalar(@albumtracks_webpage);
	$params->{'unratedtrackcount'} = $unratedTrackCount;
	$params->{'albumtracks'} = \@albumtracks_webpage;

	# batch rate album tracks
	my $albumRatingValue = $params->{'albumratingvalue'};
	if (defined($albumRatingValue)) {
		my $unratedOnly = $params->{'unratedonly'};
		main::DEBUGLOG && $log->is_debug && $log->debug('albumRatingValue = '.$albumRatingValue.' ## unratedOnly = '.Data::Dump::dump($unratedOnly));
		my $ratingSuccess = _rateAlbum($albumID, $albumRatingValue, $unratedOnly);
		if (!$ratingSuccess) {
			$params->{'failed'} = 1;
		} else {
			$params->{'albumrated'} = 1;
		}
	}
	return Slim::Web::HTTP::filltemplatefile('plugins/RatingsLight/html/ratealbumtracksoptions.html', $params);
}

sub rateAlbumTracksOptions_jive {
	my $request = shift;
	my $client = $request->client();

	if (!$request->isQuery([['ratingslight'],['ratealbumoptions']])) {
		$log->warn('incorrect command');
		$request->setStatusBadDispatch();
		return;
	}
	if (!defined $client) {
		$log->warn('client required!');
		$request->setStatusNeedsClient();
		return;
	}
	my $albumID = $request->getParam('_albumid');
	main::DEBUGLOG && $log->is_debug && $log->debug('albumID = '.Data::Dump::dump($albumID));
	return unless $albumID;

	$request->addResult('window', {text => string('PLUGIN_RATINGSLIGHT_RATEALBUM_OPTIONS')});

	my @ratingOptions = (string('PLUGIN_RATINGSLIGHT_RATEALBUM_OPTIONS_ALL'), string('PLUGIN_RATINGSLIGHT_RATEALBUM_OPTIONS_UNRATED'));

	my $cnt = 0;
	foreach (@ratingOptions) {
		my $action = {
			'go' => {
				'player' => 0,
				'cmd' => ['ratingslight', 'ratingmenu', $albumID, 1, $cnt],
			},
		};

		$request->addResultLoop('item_loop', $cnt, 'text', $_);
		$request->addResultLoop('item_loop', $cnt, 'style', 'itemNoAction');
		$request->addResultLoop('item_loop', $cnt, 'type', 'redirect');
		$request->addResultLoop('item_loop', $cnt, 'actions', $action);
		$cnt++;
	}

	$request->addResult('offset', 0);
	$request->addResult('count', $cnt);
	$request->setStatusDone();
}

sub _rateAlbumTracks {
	my $request = shift;
	my $client = $request->client();

	if (!$request->isQuery([['ratingslight'],['ratealbum']])) {
		$log->warn('incorrect command');
		$request->setStatusBadDispatch();
		return;
	}

	if (Slim::Music::Import->stillScanning) {
		main::DEBUGLOG && $log->is_debug && $log->debug('Access to rating values blocked until library scan is completed');
		$request->addResult('count', 0);
		$request->addResult('scanning', 1);
		$request->setStatusDone();
		return;
	}

	my $albumID = $request->getParam('_albumid');
	my $albumRatingValue = $request->getParam('_rating');
	my $unratedOnly = $request->getParam('_unratedonly');
	$albumID =~ s/^album_id:// if defined $albumID;
	$albumRatingValue =~ s/^rating:// if defined $albumRatingValue;
	$unratedOnly =~ s/^unratedonly:// if defined $unratedOnly;
	main::DEBUGLOG && $log->is_debug && $log->debug('albumID = '.Data::Dump::dump($albumID).' ## albumRatingValue = '.Data::Dump::dump($albumRatingValue));

	if (!defined($albumID) || $albumID !~ /^\d+\z/ || !defined($albumRatingValue) || $albumRatingValue !~ /^\d+\z/ || $albumRatingValue > 100) {
		$request->setStatusBadParams();
		return;
	}

	my $count = _rateAlbum($albumID, $albumRatingValue, $unratedOnly);

	if ($client) {
		my $message = $count ? string('PLUGIN_RATINGSLIGHT_RATEALBUM_SUCCESS') : string('PLUGIN_RATINGSLIGHT_RATEALBUM_FAILED');
		if (Slim::Buttons::Common::mode($client) !~ /^SCREENSAVER./) {
			$client->showBriefly({'line' => [string('PLUGIN_RATINGSLIGHT'), $message]}, 5);
		}
		if ($material_enabled) {
			Slim::Control::Request::executeRequest(undef, ['material-skin', 'send-notif', 'type:info', 'msg:'.$message, 'client:'.$client->id, 'timeout:5']);
		}
	}

	if (!$count) {
		$log->warn("Can't rate album. Album not found for ID: $albumID");
		$request->setStatusBadParams();
		return;
	}
	$request->addResult('count', $count + 0);
	$request->setStatusDone();
}

sub _rateAlbum {
	my ($albumID, $albumRatingValue, $unratedOnly) = @_;

	my $album = Slim::Schema->resultset('Album')->single({'id' => $albumID});
	return 0 unless $album;

	my $count = 0;
	my @playlistTracks = ();
	my @albumTracks = $album->tracks;

	if (scalar @albumTracks > 0) {
		foreach (@albumTracks) {
			if ($unratedOnly) {
				my $curTrackRating = getRatingFromDB($_, 1) || 0;
				if ($curTrackRating > 0) {
					main::DEBUGLOG && $log->is_debug && $log->debug('Not rating already rated track "'.$_->title.'"');
					next;
				}
			}
			main::DEBUGLOG && $log->is_debug && $log->debug('Setting rating of track "'.$_->title.'" to '.$albumRatingValue);
			$count++ if writeRatingToDB($_->id, $_->url, $_->urlmd5, $_, $albumRatingValue, undef, \@playlistTracks);
		}
	}
	addToRecentlyRatedPlaylist(@playlistTracks) if @playlistTracks;
	refreshAll();
	# '0E0' is true and numeric zero, i.e. album found but no track rated
	return $count || '0E0';
}


## rating menu

sub trackInfoHandlerRating {
	my ($infoItem, $client, $url, $track, $remoteMeta, $tags) = @_;
	my $rating100ScaleValue = 0;
	my $usehalfstarratings = $prefs->get('usehalfstarratings');
	my $text = string('PLUGIN_RATINGSLIGHT_RATING');
	$tags ||= {};

	my $scanning = Slim::Music::Import->stillScanning;

	# check if remote track is part of online library
	if ((Slim::Music::Info::isRemoteURL($url) == 1) && (!defined($track->extid))) {
		main::DEBUGLOG && $log->is_debug && $log->debug('Track is remote but not part of LMS library. Track URL: '.$url);
		return;
	}

	return if _isNonTrackRow($track);

	# check for dead/moved local tracks
	if ((Slim::Music::Info::isRemoteURL($url) != 1) && (!defined($track->filesize))) {
		main::DEBUGLOG && $log->is_debug && $log->debug('Track dead or moved??? Track URL: '.$url);
		return;
	}

	if ($infoItem eq 'rating') {
		$rating100ScaleValue = getRatingFromDB($track, 0);
		$text = string('PLUGIN_RATINGSLIGHT_RATING').' '.(getRatingTextLine($rating100ScaleValue));

		if ($scanning && $tags->{menuMode}) {
			return {
				type => 'text',
				name => $text,
			};
		}

		if ($tags->{menuMode}) {
			return {
				type => 'redirect',
				name => $text,
				jive => {
					actions => {
						go => {
							player => 0,
							cmd => ['ratingslight', 'ratingmenu', $track->id],
						},
					}
				},
			};
		} else {
			my $item = {
				type => 'text',
				name => $text,
				itemvalue => $rating100ScaleValue,
				usehalfstars => $usehalfstarratings,
				itemid => $track->id,
				scanning => $scanning ? 1 : 0,
				web => {
					'type' => 'htmltemplate',
					'value' => 'plugins/RatingsLight/html/trackratinginfo.html'
				},
			};

			delete $item->{type};
			return $item if $scanning;
			my @ratingValues = ();
			if ($usehalfstarratings) {
				@ratingValues = qw(100 90 80 70 60 50 40 30 20 10 0);
			} else {
				@ratingValues = qw(100 80 60 40 20 0);
			}

			my @items = ();
			foreach my $ratingValue (@ratingValues) {
				push(@items,
				{
					name => getRatingTextLine($ratingValue),
					url => \&VFD_deviceRating,
					passthrough => [$track->id, $url, $track, $ratingValue],
				});
			}
			$item->{items} = \@items;
			return $item;
		}
	}

	if ($prefs->get('displayratinghistory') && (($infoItem eq 'lastRated') || ($infoItem eq 'prevRating'))) {
		my $returnVal = 0;
		my ($persistentRating, $persistentLastRated, $persistentPreviousRating);
		my $dbh = Slim::Schema->dbh;
		my $found = 0;

		eval {
			my $sth = $dbh->prepare('select tracks_persistent.rating, tracks_persistent.lastRated, tracks_persistent.prevRating from tracks_persistent where tracks_persistent.urlmd5 = ?');
			$sth->execute($track->urlmd5);
			$sth->bind_columns(undef, \$persistentRating, \$persistentLastRated, \$persistentPreviousRating);
			$found = $sth->fetch() ? 1 : 0;
			$sth->finish();
			if (!$found) {
				$sth = $dbh->prepare('select tracks_persistent.rating, tracks_persistent.lastRated, tracks_persistent.prevRating from tracks_persistent where tracks_persistent.url = ?');
				$sth->execute($url);
				$sth->bind_columns(undef, \$persistentRating, \$persistentLastRated, \$persistentPreviousRating);
				$found = $sth->fetch() ? 1 : 0;
				$sth->finish();
			}
		};
		if ($@) {
			$log->error("Database error: $@");
		}
		main::DEBUGLOG && $log->is_debug && $log->debug('persistentRating = '.Data::Dump::dump($persistentRating).' ## persistentLastRated = '.Data::Dump::dump($persistentLastRated).' ## persistentPreviousRating = '.Data::Dump::dump($persistentPreviousRating));

		if (!defined($persistentLastRated)) {
			if (!$found) {
				$log->warn("Couldn't retrieve information for this track.\nCould be part of a (client) playlist whose track references are no longer valid after a *rescan*.\nTrack url = ".$url."\nTrack urlmd5 = ".Data::Dump::dump($track->urlmd5)) if !$scanning;
				return;
			}
			main::DEBUGLOG && $log->is_debug && $log->debug('Track "'.$track->title.'" has no rating history recorded.') if $debugVerbose;
			return;
		}

		my $displayText = '';
		if ($infoItem eq 'lastRated') {
			$returnVal = defined($persistentLastRated) ? Slim::Utils::DateTime::longDateF($persistentLastRated).", ".Slim::Utils::DateTime::timeF($persistentLastRated) : string('PLUGIN_RATINGSLIGHT_LANGSTRING_UNKNOWN');
			$displayText = string('PLUGIN_RATINGSLIGHT_LANGSTRING_LASTRATED').': '.$returnVal;
		}

		if ($infoItem eq 'prevRating') {
			$returnVal = defined($persistentPreviousRating) ? adjustRating($persistentPreviousRating)/20 : string('PLUGIN_RATINGSLIGHT_LANGSTRING_UNKNOWN');
			$displayText = string('PLUGIN_RATINGSLIGHT_LANGSTRING_PREVIOUSRATING').': '.$returnVal;
		}

		my $item = {
			type => 'text',
			name => $displayText,
			trackid => $track->id,
			urlmd5 => $track->urlmd5,
			infoitem => $infoItem,
		};
		return $item;
	}
	return;
}

sub getRatingMenu {
	my $request = shift;
	my $client = $request->client();
	my $usehalfstarratings = $prefs->get('usehalfstarratings');

	if (!$request->isQuery([['ratingslight'],['ratingmenu']])) {
		$log->warn('incorrect command');
		$request->setStatusBadDispatch();
		return;
	}
	if (!defined $client) {
		$log->warn('client required');
		$request->setStatusNeedsClient();
		return;
	}

	if (Slim::Music::Import->stillScanning) {
		scanBlockedMessage($client);
		$request->addResult('count', 0);
		$request->addResult('scanning', 1);
		$request->setStatusDone();
		return;
	}

	my $track_id = $request->getParam('_trackid');

	my $isAlbum = $request->getParam('_isalbum');
	main::DEBUGLOG && $log->is_debug && $log->debug('isAlbum = '.Data::Dump::dump($isAlbum));
	my $albumID = $track_id;

	my $cnt = 0;

	my @ratingValues = $usehalfstarratings ? qw(100 90 80 70 60 50 40 30 20 10 0) : qw(100 80 60 40 20 0);

	if ($isAlbum) {
		my $windowTitle = string('PLUGIN_RATINGSLIGHT_RATEALBUM');
		$request->addResult('window', {text => $windowTitle});

		my $unratedOnly = $request->getParam('_unratedonly');
		main::DEBUGLOG && $log->is_debug && $log->debug('unratedOnly = '.Data::Dump::dump($unratedOnly));

		foreach my $rating100ScaleValue (@ratingValues) {
			my $actions = {
				'do' => {
					'cmd' => ['ratingslight', 'ratealbum', $albumID, $rating100ScaleValue, $unratedOnly]
				},
				'play' => {
					'cmd' => ['ratingslight', 'ratealbum', $albumID, $rating100ScaleValue, $unratedOnly]
				},
			};

			my $text = getRatingTextLine($rating100ScaleValue);
			$request->addResultLoop('item_loop', $cnt, 'text', $text);
			$request->addResultLoop('item_loop', $cnt, 'actions', $actions);
			$request->addResultLoop('item_loop', $cnt, 'nextWindow', 'grandparent');

			$cnt++;
		}

	} else {
		foreach my $rating100ScaleValue (@ratingValues) {
			my $actions = {
				'do' => {
					'cmd' => ['ratingslight', 'setratingpercent', $track_id, $rating100ScaleValue]
				},
				'play' => {
					'cmd' => ['ratingslight', 'setratingpercent', $track_id, $rating100ScaleValue]
				},
			};

			my $text = getRatingTextLine($rating100ScaleValue);
			$request->addResultLoop('item_loop', $cnt, 'text', $text);
			$request->addResultLoop('item_loop', $cnt, 'actions', $actions);
			$request->addResultLoop('item_loop', $cnt, 'nextWindow', 'parent');
			$cnt++;
		}
	}

	$request->addResult('offset', 0);
	$request->addResult('count', $cnt);
	$request->setStatusDone();
}


## common subs / API

sub regTrackInfoHandlerRating {
	my $refresh = shift;
	Slim::Menu::TrackInfo->deregisterInfoProvider('ratingslightrating') if $refresh;
	Slim::Menu::TrackInfo->deregisterInfoProvider('ratingslightlastrated') if $refresh;
	Slim::Menu::TrackInfo->deregisterInfoProvider('ratingslightpreviousrating') if $refresh;

	my @contextmenupos = (
		['before', 'artwork'], # 0
		['after', 'favorites'], # 1
	);
	my $selPos = $prefs->get('ratingcontextmenupos') || 0;
	my ($posKey, $posVal) = @{$contextmenupos[$selPos]};
	main::DEBUGLOG && $log->is_debug && $log->debug('changing contextmenu position to: '.$posKey.' => '.$posVal) if $refresh;

	Slim::Menu::TrackInfo->registerInfoProvider(ratingslightrating => (
		$posKey => $posVal,
		func => sub {
			return trackInfoHandlerRating('rating', @_);
		},
	));
	Slim::Menu::TrackInfo->registerInfoProvider(ratingslightlastrated => (
		after => 'ratingslightrating',
		before => 'ratingslightpreviousrating',
		func => sub {
			return trackInfoHandlerRating('lastRated', @_);
		},
	));
	Slim::Menu::TrackInfo->registerInfoProvider(ratingslightpreviousrating => (
		after => 'ratingslightrating',
		func => sub {
			return trackInfoHandlerRating('prevRating', @_);
		},
	));
}

sub regContextMenuItems {
	Slim::Menu::TrackInfo->registerInfoProvider(ratingslightmoreratedtracksbyartist => (
		after => 'ratingslightrating',
		before => 'ratingslightmoreratedtracksinalbum',
		func => sub {
			return objectInfoHandler('trackArtist', @_);
		},
	));

	Slim::Menu::TrackInfo->registerInfoProvider(ratingslightmoreratedtracksbycomposer => (
		after => 'ratingslightrating',
		before => 'ratingslightmoreratedtracksinalbum',
		func => sub {
			return objectInfoHandler('trackComposer', @_);
		},
	));

	Slim::Menu::TrackInfo->registerInfoProvider(ratingslightmoreratedtracksinalbum => (
		after => 'ratingslightrating',
		func => sub {
			return objectInfoHandler('trackAlbum', @_);
		},
	));

	Slim::Menu::ArtistInfo->registerInfoProvider(ratingslightratedtracksbyartist => (
		after => 'addartist',
		before => 'ratingslightratedtracksbyartistcomposer',
		func => sub {
			return objectInfoHandler('artist', @_);
		},
	));
	Slim::Menu::ArtistInfo->registerInfoProvider(ratingslightratedtracksbyartistcomposer => (
		after => 'addartist',
		func => sub {
			return objectInfoHandler('artistcomposer', @_);
		},
	));
	Slim::Menu::AlbumInfo->registerInfoProvider(ratingslightratedtracksinalbum => (
		after => 'addalbum',
		func => sub {
			return objectInfoHandler('album', @_);
		},
	));
	Slim::Menu::AlbumInfo->registerInfoProvider(ratingslightratealbum => (
		after => 'ratingslightratedtracksinalbum',
		func => sub {
			return rateAlbumContextMenu(@_);
		},
	));
	Slim::Menu::GenreInfo->registerInfoProvider(ratingslightratedtracksingenre => (
		after => 'addgenre',
		func => sub {
			return objectInfoHandler('genre', @_);
		},
	));
	Slim::Menu::YearInfo->registerInfoProvider(ratingslightratedtracksfromyear => (
		after => 'addyear',
		before => 'ratingslightratedtracksfromdecade',
		func => sub {
			return objectInfoHandler('year', @_);
		},
	));
	Slim::Menu::YearInfo->registerInfoProvider(ratingslightratedtracksfromdecade => (
		after => 'addyear',
		func => sub {
			return objectInfoHandler('decade', @_);
		},
	));
	Slim::Menu::PlaylistInfo->registerInfoProvider(ratingslightratedtracksinplaylist => (
		after => 'addplaylist',
		func => sub {
			return objectInfoHandler('playlist', @_);
		},
	));
}

sub objectInfoHandler {
	my ($objectType, $client, $url, $obj, $remoteMeta, $tags) = @_;
	$tags ||= {};
	main::DEBUGLOG && $log->is_debug && $log->debug('objectType = '.$objectType.' ## url = '.Data::Dump::dump($url));
	if (Slim::Music::Import->stillScanning) {
		main::DEBUGLOG && $log->is_debug && $log->debug('Not available until library scan is completed');
		return;
	}

	my $trackID = 0;
	my $vfd = 0;
	my $objectID = $obj->id unless ($objectType eq 'year' || $objectType eq 'decade');
	my $objectName;
	if ($objectType eq 'year' || $objectType eq 'decade') {
		$objectName = "".$obj;
	} else {
		$objectName = $obj->name;
	}
	my $curTrackRating = 0;

	if ($objectType eq 'trackAlbum' || $objectType eq 'trackArtist' || $objectType eq 'trackComposer') {
		# check if remote track is part of online library
		if ((Slim::Music::Info::isRemoteURL($url) == 1) && (!defined($obj->extid))) {
			main::DEBUGLOG && $log->is_debug && $log->debug('Track is remote but not part of LMS library. Track URL: '.$url);
			return;
		}

		return if _isNonTrackRow($obj);

		# check for dead/moved local tracks
		if ((Slim::Music::Info::isRemoteURL($url) != 1) && (!defined($obj->filesize))) {
			main::DEBUGLOG && $log->is_debug && $log->debug('Track dead or moved??? Track URL: '.$url);
			return;
		}
	}
	my $menuItemTitlePrefixString;

	if ($objectType eq 'trackAlbum') {
		$objectType = 'album';
		$trackID = $objectID;
		if ($obj->album) {
			$objectID = $obj->album->id;
		} else {
			main::DEBUGLOG && $log->is_debug && $log->debug('Track has no album. Cannot retrieve album id.');
			return;
		}
		$objectName = $obj->album->name;
		$curTrackRating = getRatingFromDB($obj);
		$vfd = 1;
	}

	if ($objectType eq 'trackArtist') {
		$objectType = 'artist';
		$trackID = $objectID;
		if ($obj->artist) {
			$objectID = $obj->artist->id;
		} else {
			main::DEBUGLOG && $log->is_debug && $log->debug('Track has no artist. Cannot retrieve artist id.');
			return;
		}
		$objectName = $obj->artist->name;
		$curTrackRating = getRatingFromDB($obj);
		$vfd = 1;
	}

	if ($objectType eq 'trackComposer') {
		$objectType = 'composer';
		$trackID = $objectID;

		# get composer name + id
		my %cond = ();
		my %attr = (
			'group_by' => 'me.id',
		);

		$cond{'contributorTracks.track'} = $trackID;
		$cond{'contributorTracks.role'} = 2;
		$attr{'join'} = ['contributorTracks'];

		my $composer = Slim::Schema->rs('Contributor')->search(\%cond, \%attr)->first;
		main::DEBUGLOG && $log->is_debug && $log->debug('composer = '.Data::Dump::dump($composer)) if $debugVerbose;

		if ($composer) {
			$objectID = $composer->id;
		} else {
			main::DEBUGLOG && $log->is_debug && $log->debug('Track has no composer. Cannot retrieve composer id.');
			return;
		}

		$objectName = $composer->name;
		$curTrackRating = getRatingFromDB($obj);
		$vfd = 1;
	}


	if ($objectType eq 'artistcomposer') {
		# check if artist (objectID) is also composer
		my %cond = ();
		my %attr = (
			'group_by' => 'me.id',
		);

		$cond{'contributorTracks.contributor'} = $objectID;
		$cond{'contributorTracks.role'} = 2;
		$attr{'join'} = ['contributorTracks'];

		my $composer = Slim::Schema->rs('Contributor')->search(\%cond, \%attr)->first;
		main::DEBUGLOG && $log->is_debug && $log->debug('composer = '.Data::Dump::dump($composer)) if $debugVerbose;
		if (!$composer) {
			main::DEBUGLOG && $log->is_debug && $log->debug('Artist is not listed a composer for any tracks.');
			return;
		}

		$objectName = $obj->name;
		$vfd = 1;
	}

	$objectName = trimStringLength($objectName, 70);
	my $titlemore = $curTrackRating > 0 ? 1 : undef;

	if ($objectType eq 'album') {
		$menuItemTitlePrefixString = $curTrackRating > 0 ? string('PLUGIN_RATINGSLIGHT_MENUS_MORERATEDTRACKSINALBUM') : string('PLUGIN_RATINGSLIGHT_MENUS_RATEDTRACKSINALBUM');
	}
	if ($objectType eq 'artist') {
		$objectName = trimStringLength($objectName, 50);
		$menuItemTitlePrefixString = $curTrackRating > 0 ? string('PLUGIN_RATINGSLIGHT_MENUS_MORERATEDTRACKSBYARTIST') : string('PLUGIN_RATINGSLIGHT_MENUS_RATEDTRACKSBYARTIST');
	}
	if ($objectType eq 'composer' || $objectType eq 'artistcomposer') {
		$objectName = trimStringLength($objectName, 50);
		$menuItemTitlePrefixString = ($curTrackRating && $curTrackRating > 0) ? string('PLUGIN_RATINGSLIGHT_MENUS_MORERATEDTRACKSBYCOMPOSER') : string('PLUGIN_RATINGSLIGHT_MENUS_RATEDTRACKSBYCOMPOSER');
	}
	if ($objectType eq 'genre') {
		$menuItemTitlePrefixString = string('PLUGIN_RATINGSLIGHT_MENUS_RNDSELRATEDTRACKSINGENRE');
	}
	if ($objectType eq 'year') {
		$menuItemTitlePrefixString = string('PLUGIN_RATINGSLIGHT_MENUS_RNDSELRATEDTRACKSFROMYEAR');
		$objectID = $obj;
	}
	if ($objectType eq 'decade') {
		$menuItemTitlePrefixString = string('PLUGIN_RATINGSLIGHT_MENUS_RNDSELRATEDTRACKSFROMDECADE');
		$objectID = floor($obj/10) * 10 + 0;
		$objectName = $objectID.'s';
	}
	if ($objectType eq 'playlist') {
		$menuItemTitlePrefixString = string('PLUGIN_RATINGSLIGHT_MENUS_RATEDTRACKSINPLAYLIST');
	}

	my $menuItemTitle = $menuItemTitlePrefixString.' '.$objectName;
	my $trackCount = getRatedTracks(1, $client, $objectType, $objectID, $trackID, undef);

	if ($trackCount > 0) {
		if ($tags->{menuMode}) {
			return {
				type => 'redirect',
				name => $menuItemTitle,
				jive => {
					actions => {
						go => {
							player => 0,
							cmd => ['ratingslight', 'ratedtracksmenu'],
							params => {
								'trackid' => $trackID,
								'objectid' => $objectID,
								'objecttype' => $objectType,
								'objectname' => $objectName,
								'titlemore' => $titlemore,
							},
						},
					}
				},
				favorites => 0,
			};
		} else {
			my $item = {
				type => 'text',
				name => $menuItemTitlePrefixString.' '.$objectName,
				prefix => $menuItemTitlePrefixString,
				objectname => $objectName,
				objecttype => $objectType,
				objectid => $objectID,
				trackid => $trackID,
				titlemore => $titlemore,
				web => {
					'type' => 'htmltemplate',
					'value' => 'plugins/RatingsLight/html/showratedtracks.html'
				},
			};

			if ($vfd == 1) {
				delete $item->{type};
				my @items = ();
				my $ratedsongs = VFD_ratedtracks($client, $objectType, $objectID, $trackID);
				$item->{items} = \@{$ratedsongs};
			}
			return $item;
		}
	} else {
		return;
	}
}

sub getRatedTracks {
	my ($countOnly, $client, $objectType, $objectID, $currentTrackID, $listlimit) = @_;
	main::DEBUGLOG && $log->is_debug && $log->debug('objectType = '.$objectType.' ## countOnly = '.$countOnly.' ## trackID = '.$currentTrackID.' ## thisID = '.$objectID);

	unless ($validObjectTypes{$objectType}) {
		$log->warn('No valid objectType');
		return 0;
	}

	my $currentLibrary = Slim::Music::VirtualLibraries->getLibraryIdForClient($client);
	my $sqlstatement = ($countOnly == 1 ? 'select count(*)' : 'select tracks.id').' from tracks';
	my @bind_params = ();

	if ((defined $currentLibrary) && ($currentLibrary ne '')) {
		$sqlstatement .= ' join library_track on library_track.track = tracks.id and library_track.library = ?';
		push @bind_params, $currentLibrary;
	}

	if ($objectType eq 'genre') {
		$sqlstatement .= ' join genre_track on genre_track.track = tracks.id and genre_track.genre = ?';
		push @bind_params, $objectID;
	} elsif ($objectType eq 'playlist') {
		$sqlstatement .= ' join playlist_track on tracks.url = playlist_track.track and playlist_track.playlist = ?';
		push @bind_params, $objectID;
	} elsif ($objectType eq 'composer' || $objectType eq 'artistcomposer') {
		$sqlstatement .= ' join contributor_track on tracks.id = contributor_track.track and contributor_track.contributor = ? and contributor_track.role = 2';
		push @bind_params, $objectID;
	}

	$sqlstatement .= ' join tracks_persistent on tracks_persistent.urlmd5 = tracks.urlmd5 and ifnull(tracks_persistent.rating, 0) > 0 where tracks.audio = 1 and tracks.id != ?';
	push @bind_params, $currentTrackID;

	if ($objectType eq 'artist') {
		$sqlstatement .= ' and tracks.primary_artist = ?';
		push @bind_params, $objectID;
	} elsif ($objectType eq 'album') {
		$sqlstatement .= ' and tracks.album = ?';
		push @bind_params, $objectID;
	} elsif ($objectType eq 'decade') {
		$sqlstatement .= ' and tracks.year >= ? and tracks.year < ?';
		push @bind_params, $objectID, $objectID + 10;
	} elsif ($objectType eq 'year') {
		$sqlstatement .= ' and tracks.year = ?';
		push @bind_params, $objectID;
	}

	if ($countOnly == 0) {
		if ($objectType eq 'artist' || $objectType eq 'album' || $objectType eq 'playlist') {
			$sqlstatement .= ' limit ?';
			push @bind_params, $listlimit;
		} elsif ($objectType eq 'genre' || $objectType eq 'year' || $objectType eq 'decade') {
			$sqlstatement .= ' order by random() limit ?';
			push @bind_params, $listlimit;
		}
	}

	my @ratedtracks = ();
	my $trackCount = 0;
	my $dbh = Slim::Schema->dbh;
	eval {
		my $sth = $dbh->prepare($sqlstatement);
		$sth->execute(@bind_params) or do { return \@ratedtracks; };

		if ($countOnly == 1) {
			$trackCount = $sth->fetchrow;
		} else {
			my ($trackID, $track);
			$sth->bind_col(1, \$trackID);

			while ($sth->fetch()) {
				$track = Slim::Schema->resultset('Track')->single({'id' => $trackID});
				push @ratedtracks, $track;
			}
		}
		$sth->finish();
	};
	if ($@) {
		$log->error("Database error in getRatedTracks: $@");
	}

	if ($countOnly == 1) {
		main::DEBUGLOG && $log->is_debug && $log->debug('Pre-check found '.$trackCount.($trackCount == 1 ? ' rated track' : ' rated tracks')." for $objectType with ID: $objectID");
		return $trackCount;
	} else {
		main::DEBUGLOG && $log->is_debug && $log->debug('Fetched '.scalar(@ratedtracks).(scalar(@ratedtracks) == 1 ? ' rated track' : ' rated tracks')." for $objectType with ID: $objectID");
		return \@ratedtracks;
	}
}

sub getRatedTracksAPI {
	my $request = shift;

	if ($request->isNotQuery([['ratingslight'],['ratedtracks']])) {
		$request->setStatusBadDispatch();
		return;
	}

	my $objectType = $request->getParam('objecttype');
	my $objectID = $request->getParam('objectid');
	my $trackID = $request->getParam('trackid') || 0;
	my $limit = $request->getParam('limit') || $prefs->get('ratedtrackslimit');

	if (!$objectType || !$validObjectTypes{$objectType} || !defined $objectID || $objectID !~ /^\d+$/ || $trackID !~ /^\d+$/ || $limit !~ /^\d+$/) {
		$request->setStatusBadParams();
		return;
	}
	$objectID = floor($objectID / 10) * 10 if $objectType eq 'decade';
	$limit = 200 if $limit > 200;

	if (Slim::Music::Import->stillScanning) {
		$request->addResult('count', 0);
		$request->addResult('scanning', 1);
		$request->setStatusDone();
		return;
	}

	my $client = $request->client();
	my $count = getRatedTracks(1, $client, $objectType, $objectID, $trackID, undef);
	$request->addResult('count', $count);

	if ($count > 0 && !$request->getParam('countonly')) {
		my $ratedtracks = getRatedTracks(0, $client, $objectType, $objectID, $trackID, $limit);
		$request->addResult('track_ids', join(',', map {$_->id} grep {defined} @{$ratedtracks}));
	}
	$request->setStatusDone();
}


## show rated tracks menus - WEB

sub handleRatedWebTrackList {
	my ($client, $params, $callback, $httpClient, $response) = @_;
	my $ratedtrackslimit = $prefs->get('ratedtrackslimit');

	## execute action if action and action track id(s) provided
	my $action = $params->{'action'};
	main::DEBUGLOG && $log->is_debug && $log->debug('action = '.Data::Dump::dump($action));
	my $actionTrackIDs = $params->{'actiontrackids'};
	main::DEBUGLOG && $log->is_debug && $log->debug('actionTrackIDs = '.Data::Dump::dump($actionTrackIDs));

	if ($action && ($action eq 'load' || $action eq 'insert' || $action eq 'add') && $actionTrackIDs) {
		if (!$client) {
			$log->warn('Client required. Can\'t proceed.');
			return;
		}
		$client->execute(['playlistcontrol', 'cmd:'.$action, 'track_id:'.$actionTrackIDs]);
	}

	my $trackID = $params->{trackid} || 0;
	my $objectType = $params->{objecttype};
	my $objectID = $params->{objectid};
	my $objectName = $params->{objectname};
	main::DEBUGLOG && $log->is_debug && $log->debug('objectType = '.$objectType.' ## objectID = '.$objectID.' ## trackID = '.$trackID);

	my $ratedtracks = getRatedTracks(0, $client, $objectType, $objectID, $trackID, $ratedtrackslimit);
	if (!scalar @{$ratedtracks}) {
		$log->warn('No rated tracks found for objectType = '.Data::Dump::dump($objectType).' ## objectID = '.Data::Dump::dump($objectID));
		return;
	}

	my @ratedtracks_webpage = ();
	my @alltrackids = ();

	foreach my $ratedtrack (@{$ratedtracks}) {
		my $track_id = $ratedtrack->id;
		my $ratingtext = getRatingTextLine(getRatingFromDB($ratedtrack), 'appended');
		my $tracktitle = trimStringLength($ratedtrack->title, 70).$ratingtext;
		my $artworkID = $ratedtrack->album ? $ratedtrack->album->artwork : undef;
		my $artistname = $ratedtrack->artist ? trimStringLength($ratedtrack->artist->name, 80) : string('NO_ARTIST');
		my $artistID = $ratedtrack->artist ? $ratedtrack->artist->id : '';
		my $albumname = $ratedtrack->album ? trimStringLength($ratedtrack->album->name, 80) : string('NO_ALBUM');
		my $albumID = $ratedtrack->album ? $ratedtrack->album->id : '';

		if ($objectType eq 'album') {
			push (@ratedtracks_webpage, {trackid => $track_id, tracktitle => $tracktitle, artistname => $artistname, artistID => $artistID, artworkid => $artworkID});
		} elsif ($objectType eq 'artist') {
			push (@ratedtracks_webpage, {trackid => $track_id, tracktitle => $tracktitle, albumname => $albumname, albumID => $albumID, artworkid => $artworkID});
		} elsif ($objectType eq 'genre' || $objectType eq 'year' || $objectType eq 'decade' || $objectType eq 'playlist' || $objectType eq 'composer' || $objectType eq 'artistcomposer') {
			push (@ratedtracks_webpage, {trackid => $track_id, tracktitle => $tracktitle, artistname => $artistname, artistID => $artistID, albumname => $albumname, albumID => $albumID, artworkid => $artworkID});
		}
		push @alltrackids, $track_id;
	}
	my $listalltrackids = join (',', @alltrackids);

	my $listheadername;
	if ($objectType eq 'album') {
		$listheadername = (@{$ratedtracks})[0]->album->name;
	} elsif ($objectType eq 'artist') {
		$listheadername = (@{$ratedtracks})[0]->artist->name;
	} elsif ($objectType eq 'genre') {
		$listheadername = (@{$ratedtracks})[0]->genre->name;
	} elsif ($objectType eq 'year') {
		$listheadername = ''.(@{$ratedtracks})[0]->year;
	} elsif ($objectType eq 'decade') {
		$listheadername = (floor(((@{$ratedtracks})[0]->year)/10) * 10 + 0).'s';
	} elsif ($objectType eq 'composer' || $objectType eq 'artistcomposer') {
		$listheadername = $objectName || 'this composer';
	} elsif ($objectType eq 'playlist') {
		$listheadername = $objectName || 'this playlist';
	}

	$listheadername = trimStringLength($listheadername, 50);
	$params->{listheadername} = $listheadername;
	$params->{trackcount} = scalar(@ratedtracks_webpage);
	$params->{alltrackids} = $listalltrackids;
	$params->{ratedtracks} = \@ratedtracks_webpage;
	return Slim::Web::HTTP::filltemplatefile('plugins/RatingsLight/html/showratedtrackslist.html', $params);
}


## show rated tracks menus - JIVE

sub getRatedTracksMenu {
	my $ratedtrackslimit = $prefs->get('ratedtrackslimit');
	my $request = shift;
	my $client = $request->client();

	if (!$request->isQuery([['ratingslight'],['ratedtracksmenu']])) {
		$log->warn('incorrect command');
		$request->setStatusBadDispatch();
		return;
	}
	if (!defined $client) {
		$log->warn('client required!');
		$request->setStatusNeedsClient();
		return;
	}

	if (Slim::Music::Import->stillScanning) {
		$request->addResult('count', 0);
		$request->addResult('scanning', 1);
		$request->setStatusDone();
		return;
	}

	my $trackID = $request->getParam('trackid') || 0;
	my $thisID = $request->getParam('objectid');
	my $objectName = $request->getParam('objectname');
	my $objectType = $request->getParam('objecttype');
	my $titlemore = $request->getParam('titlemore');
	main::DEBUGLOG && $log->is_debug && $log->debug('paramsCopy = '.Data::Dump::dump($request->getParamsCopy())) if $debugVerbose;

	my $ratedtracks = getRatedTracks(0, $client, $objectType, $thisID, $trackID, $ratedtrackslimit);
	if (!scalar @{$ratedtracks}) {
		$log->warn('No rated tracks found for objectType = '.Data::Dump::dump($objectType).' ## objectID = '.Data::Dump::dump($thisID));
		$request->setStatusDone();
		return;
	}

	my %menuStyle = ();
	$menuStyle{'titleStyle'} = 'mymusic';
	$menuStyle{'menuStyle'} = 'album';
	$menuStyle{'windowStyle'} = 'icon_list';

	my $menuTitlePrefixString = '';
	if ($objectType eq 'album') {
		$menuTitlePrefixString = $titlemore ? string('PLUGIN_RATINGSLIGHT_MENUS_MORERATEDTRACKSINALBUM_LISTHEADER') : string('PLUGIN_RATINGSLIGHT_MENUS_RATEDTRACKSINALBUM_LISTHEADER');
	}
	if ($objectType eq 'artist') {
		$objectName = trimStringLength($objectName, 50);
		$menuTitlePrefixString = $titlemore ? string('PLUGIN_RATINGSLIGHT_MENUS_MORERATEDTRACKSBYARTIST_LISTHEADER') : string('PLUGIN_RATINGSLIGHT_MENUS_RATEDTRACKSBYARTIST_LISTHEADER');
	}
	if ($objectType eq 'composer' || $objectType eq 'artistcomposer') {
		$objectName = trimStringLength($objectName, 50);
		$menuTitlePrefixString = $titlemore ? string('PLUGIN_RATINGSLIGHT_MENUS_MORERATEDTRACKSBYCOMPOSER_LISTHEADER') : string('PLUGIN_RATINGSLIGHT_MENUS_RATEDTRACKSBYCOMPOSER_LISTHEADER');
	}
	if ($objectType eq 'genre') {
		$menuTitlePrefixString = string('PLUGIN_RATINGSLIGHT_MENUS_RNDSELRATEDTRACKSINGENRE_LISTHEADER');
	}
	if ($objectType eq 'year') {
		$menuTitlePrefixString = string('PLUGIN_RATINGSLIGHT_MENUS_RNDSELRATEDTRACKSFROMYEAR_LISTHEADER');
	}
	if ($objectType eq 'decade') {
		$menuTitlePrefixString = string('PLUGIN_RATINGSLIGHT_MENUS_RNDSELRATEDTRACKSFROMDECADE_LISTHEADER');
	}
	if ($objectType eq 'playlist') {
		$menuTitlePrefixString = string('PLUGIN_RATINGSLIGHT_MENUS_RATEDTRACKSINALBUM_LISTHEADER');
	}

	$menuStyle{'text'} = $menuTitlePrefixString.' '.$objectName;
	$request->addResult('window',\%menuStyle);

	my $cnt = 0;
	my $trackCount = scalar(@{$ratedtracks});
	if ($trackCount > 1) {
		$cnt = 1;
	}
	my @alltrackids = ();

	foreach my $ratedtrack (@{$ratedtracks}) {
		if ($ratedtrack->coverid) {
			$request->addResultLoop('item_loop', $cnt, 'icon-id', $ratedtrack->coverid);
		} else {
			$request->addResultLoop('item_loop', $cnt, 'icon', 'plugins/RatingsLight/html/images/coverplaceholder.png');
		}
		push @alltrackids, $ratedtrack->id;

		my ($tracktitle, $ratingtext, $returntext) = '';
		my $rating100ScaleValue = getRatingFromDB($ratedtrack);
		$ratingtext = getRatingTextLine($rating100ScaleValue, 'appended');
		$tracktitle = trimStringLength($ratedtrack->title, 60);

		if ($objectType eq 'album') {
			my $artistname = $ratedtrack->artist ? trimStringLength($ratedtrack->artist->name, 70) : string('NO_ARTIST');
			$returntext = $tracktitle.$ratingtext."\n".$artistname;
		} elsif ($objectType eq 'artist') {
			my $albumname = $ratedtrack->album ? trimStringLength($ratedtrack->album->name, 70) : string('NO_ALBUM');
			$returntext = $tracktitle.$ratingtext."\n".$albumname;
		} else {
			my $sepchar = HTML::Entities::decode_entities('&#x2022;'); # "bullet" - HTML Entity (hex): &#x2022;
			my $artistname = $ratedtrack->artist ? trimStringLength($ratedtrack->artist->name, 70) : string('NO_ARTIST');
			my $albumname = $ratedtrack->album ? trimStringLength($ratedtrack->album->name, 70) : string('NO_ALBUM');
			$returntext = $tracktitle.$ratingtext."\n".$artistname.' '.$sepchar.' '.$albumname;
		}

		my $actions = {
			'go' => {
				'player' => 0,
				'cmd' => ['ratingslight', 'actionsmenu', 'track_id:'.$ratedtrack->id, 'allsongs:0'],
			},
		};

		$request->addResultLoop('item_loop', $cnt, 'type', 'redirect');
		$request->addResultLoop('item_loop', $cnt, 'actions', $actions);
		$request->addResultLoop('item_loop', $cnt, 'text', $returntext);
		$cnt++;
	}

	if ($trackCount > 1) {
		my $listalltrackids = join (',', @alltrackids);
		my $actions = {
			'go' => {
				'player' => 0,
				'cmd' => ['ratingslight', 'actionsmenu', 'track_id:'.$listalltrackids, 'allsongs:1'],
			},
		};
		$request->addResultLoop('item_loop', 0, 'type', 'redirect');
		$request->addResultLoop('item_loop', 0, 'actions', $actions);
		$request->addResultLoop('item_loop', 0, 'icon', 'plugins/RatingsLight/html/images/coverplaceholder.png');
		$request->addResultLoop('item_loop', 0, 'text', string('PLUGIN_RATINGSLIGHT_MENUS_RATEDTRACKS_MENU_ALLSONGS').' ('.$trackCount.')');
		$cnt++;
	}

	$request->addResult('offset', 0);
	$request->addResult('count', $cnt);
	$request->setStatusDone();
}

sub getActionsMenu {
	my $request = shift;
	if (!$request->isQuery([['ratingslight'],['actionsmenu']])) {
		$log->warn('incorrect command');
		$request->setStatusBadDispatch();
		return;
	}

	my $trackID = $request->getParam('track_id');
	my $allsongs = $request->getParam('allsongs');

	$request->addResult('window', {
		menustyle => 'album',
	});

	my $actionsmenuitems = [
		{
			itemtext => string('PLUGIN_RATINGSLIGHT_MENUS_RATEDTRACKS_MENU_PLAYNOW'),
			itemcmd1 => 'playlistcontrol',
			itemcmd2 => 'load'
		},
		{
			itemtext => string('PLUGIN_RATINGSLIGHT_MENUS_RATEDTRACKS_MENU_PLAYNEXT'),
			itemcmd1 => 'playlistcontrol',
			itemcmd2 => 'insert'
		},
		{
			itemtext => string('PLUGIN_RATINGSLIGHT_MENUS_RATEDTRACKS_MENU_APPEND'),
			itemcmd1 => 'playlistcontrol',
			itemcmd2 => 'add'
		},
		{
			itemtext => string('PLUGIN_RATINGSLIGHT_MENUS_RATEDTRACKS_MENU_MOREINFO'),
			itemcmd1 => 'trackinfo',
			itemcmd2 => 'items'
		}];

	my $cnt = 0;
	foreach my $menuitem (@{$actionsmenuitems}) {
		my $menuitemtext = $menuitem->{'itemtext'};
		my $menuitemcmd1 = $menuitem->{'itemcmd1'};
		my $menuitemcmd2 = $menuitem->{'itemcmd2'};
		my $actions;

		unless (($menuitemcmd1 eq 'trackinfo') && ($allsongs == 1)) {
			my $thisitem->{'actionParam'} = 'track_id';

			if ($menuitemcmd1 eq 'trackinfo') {
				my %itemParams = (
					'track_id' => $trackID,
					'menu' => 1,
					'usecontextmenu' => 1,
				);
				$actions = {
					'go' => {
						'player' => 0,
						'cmd' => [$menuitemcmd1, $menuitemcmd2],
						'params' => {
							'menu' => 1,
							$thisitem->{'actionParam'} => $trackID,
						},
					},
					'play' => {
						'player' => 0,
						'cmd' => [$menuitemcmd1, $menuitemcmd2],
						'params' => {
							'menu' => 1,
							$thisitem->{'actionParam'} => $trackID,
						},
					}
				};
			} else {
				$actions = {
					'go' => {
						'player' => 0,
						'cmd' => [$menuitemcmd1, 'cmd:'.$menuitemcmd2, 'track_id:'.$trackID],
					},
					'play' => {
						'player' => 0,
						'cmd' => [$menuitemcmd1, 'cmd:'.$menuitemcmd2, 'track_id:'.$trackID],
					}
				};
				$request->addResultLoop('item_loop',$cnt,'nextWindow','parent');
			}

			$request->addResultLoop('item_loop',$cnt,'actions',$actions);
			$request->addResultLoop('item_loop',$cnt,'text',$menuitemtext);
			$request->addResultLoop('item_loop',$cnt,'style', 'itemplay') unless $menuitemcmd1 eq 'trackinfo';
			$cnt++;
		}
	}
	$request->addResult('offset',0);
	$request->addResult('count',$cnt);
	$request->setStatusDone();
}


## show rated tracks menus - VF devices
# only objectType trackArtist + trackAlbum

sub VFD_ratedtracks {
	my ($client, $objectType, $thisID, $trackID) = @_;
	my $ratedtrackslimit = $prefs->get('ratedtrackslimit');
	main::DEBUGLOG && $log->is_debug && $log->debug('objectType = '.$objectType.' ## thisID = '.$thisID.' ## trackID = '.$trackID);

	my $ratedtracks = getRatedTracks(0, $client, $objectType, $thisID, $trackID, $ratedtrackslimit);
	my @vfd_ratedtracks = ();
	my @alltrackids = ();

	foreach my $ratedtrack (@{$ratedtracks}) {
		my $track_id = $ratedtrack->id;
		push @alltrackids, $track_id;
		my $tracktitle = $ratedtrack->title;
		$tracktitle = trimStringLength($tracktitle, 70);

		my $rating100ScaleValue = getRatingFromDB($ratedtrack);
		my $ratingtext = getRatingTextLine($rating100ScaleValue, 'appended');
		$tracktitle = $tracktitle.$ratingtext;
		push (@vfd_ratedtracks, {
			type => 'redirect',
			name => $tracktitle,
			items => [
				{
					name => string('PLUGIN_RATINGSLIGHT_MENUS_RATEDTRACKS_MENU_PLAYNOW'),
					type => 'redirect',
					url => \&VFD_execActions,
					passthrough => [$track_id, 'load', string('PLUGIN_RATINGSLIGHT_MENUS_RATEDTRACKS_MENU_PLAYNOW_MSG')],
				},
				{
					name => string('PLUGIN_RATINGSLIGHT_MENUS_RATEDTRACKS_MENU_PLAYNEXT'),
					type => 'redirect',
					url => \&VFD_execActions,
					passthrough => [$track_id, 'insert', string('PLUGIN_RATINGSLIGHT_MENUS_RATEDTRACKS_MENU_PLAYNEXT_MSG')],
				},
				{
					name => string('PLUGIN_RATINGSLIGHT_MENUS_RATEDTRACKS_MENU_APPEND'),
					type => 'redirect',
					url => \&VFD_execActions,
					passthrough => [$track_id, 'add', string('PLUGIN_RATINGSLIGHT_MENUS_RATEDTRACKS_MENU_APPEND_MSG')],
				},
			]
		});
	}
	my $trackCount = scalar(@vfd_ratedtracks);
	if ($trackCount > 1) {
		my $listalltrackids = join (',', @alltrackids);
		unshift @vfd_ratedtracks, {
			type => 'redirect',
			name => string('PLUGIN_RATINGSLIGHT_MENUS_RATEDTRACKS_MENU_ALLSONGS'),
			items => [
				{
					name => string('PLUGIN_RATINGSLIGHT_MENUS_RATEDTRACKS_MENU_PLAYNOW'),
					type => 'redirect',
					url => \&VFD_execActions,
					passthrough => [$listalltrackids, 'load', string('PLUGIN_RATINGSLIGHT_MENUS_RATEDTRACKS_MENU_PLAYNOW_MSG_ALL')],
				},
				{
					name => string('PLUGIN_RATINGSLIGHT_MENUS_RATEDTRACKS_MENU_PLAYNEXT'),
					type => 'redirect',
					url => \&VFD_execActions,
					passthrough => [$listalltrackids, 'insert', string('PLUGIN_RATINGSLIGHT_MENUS_RATEDTRACKS_MENU_PLAYNEXT_MSG_ALL')],
				},
				{
					name => string('PLUGIN_RATINGSLIGHT_MENUS_RATEDTRACKS_MENU_APPEND'),
					type => 'redirect',
					url => \&VFD_execActions,
					passthrough => [$listalltrackids, 'add', string('PLUGIN_RATINGSLIGHT_MENUS_RATEDTRACKS_MENU_APPEND_MSG_ALL')],
				},
			]
		};
	}
	return \@vfd_ratedtracks;
}

sub VFD_execActions {
	my ($client, $callback, $params, $trackID, $action, $cbtext) = @_;
	main::DEBUGLOG && $log->is_debug && $log->debug('action = '.$action);

	my @actionargs = ('playlistcontrol', 'cmd:'.$action, 'track_id:'.$trackID);
	$client->execute(\@actionargs);

	$callback->([{
		type => 'text',
		name => $cbtext,
		showBriefly => 1, popback => 2,
		favorites => 0, refresh => 1
	}]);
}


## import, export, adjust

sub importRatingsFromPlaylist {
	my $playlistimport_maxtracks = $prefs->get('playlistimport_maxtracks');
	if (Slim::Music::Import->stillScanning) {
		main::DEBUGLOG && $log->is_debug && $log->debug('Access to rating values blocked until library scan is completed');
		return;
	}
	if ($prefs->get('status_batchratingplaylisttracks') == 1) {
		$log->warn('Import is already in progress, please wait for the previous import to finish');
		return;
	}
	$prefs->set('status_batchratingplaylisttracks', 1);
	my $started = time();

	my $playlistid = $prefs->get('ratethisplaylistid');
	my $rating100ScaleValue = $prefs->get('ratethisplaylistrating');
	my $queryresult = Slim::Control::Request::executeRequest(undef, ['playlists', 'tracks', '0', $playlistimport_maxtracks, 'playlist_id:'.$playlistid, 'tags:Eux']);
	my $statuscode = $queryresult->{'_status'};
	main::DEBUGLOG && $log->is_debug && $log->debug('Status of query result = '.$statuscode);
	if ($statuscode == 101) {
		$log->warn("Warning: Can't import ratings from this playlist. Please check playlist for invalid tracks (dead, moved...) or remote tracks that are not part of this library.");
		return;
	}

	my $playlisttrackcount = $queryresult->getResult('count');
	if ($playlisttrackcount > 0) {
		my $playlisttracksarray = $queryresult->getResult('playlisttracks_loop');
		my @ratableTracks = ();
		my $ignoredtracks = 0;

		foreach my $playlisttrack (@{$playlisttracksarray}) {
			my $trackURL = $playlisttrack->{'url'};
			my $trackID = $playlisttrack->{'id'};
			if (defined($playlisttrack->{'remote'}) && ($playlisttrack->{'remote'} == 1)) {
				if (!defined($playlisttrack->{'extid'})) {
					main::DEBUGLOG && $log->is_debug && $log->debug('Track is remote but not part of LMS library: '.$playlisttrack->{'title'});
					$playlisttrackcount--;
					$ignoredtracks++;
					next;
				}
				push @ratableTracks, $playlisttrack;
			} else {
				my $thistrack = Slim::Schema->resultset('Track')->objectForUrl($trackURL);
				if (!defined($thistrack->filesize)) {
					main::DEBUGLOG && $log->is_debug && $log->debug('Ignoring this track, track dead or moved??? Track URL: '.$trackURL);
					$playlisttrackcount--;
					$ignoredtracks++;
					next;
				}
				push @ratableTracks, $playlisttrack;
			}
		}

		if (scalar (@ratableTracks) > 0) {
			foreach my $thisTrack (@ratableTracks) {
				writeRatingToDB($thisTrack->{'id'}, $thisTrack->{'url'}, undef, undef, $rating100ScaleValue, 1);
			}
			main::INFOLOG && $log->is_info && $log->info('Playlist (ID: '.$playlistid.') contained '.(scalar (@ratableTracks)).(scalar (@ratableTracks) == 1 ? ' track' : ' tracks').' that could be rated.');
			refreshAll();
		} else {
			main::INFOLOG && $log->is_info && $log->info('Playlist (ID: '.$playlistid.') contained no tracks that could be rated.');
		}
		if ($ignoredtracks > 0) {
			$log->warn($ignoredtracks.($ignoredtracks == 1 ? ' track was' : ' tracks were')." ignored in total (couldn't be rated). Set log level to INFO for more details.");
		}
	}

	main::DEBUGLOG && $log->is_debug && $log->debug('Rating playlist tracks completed after '.(time() - $started).' seconds.');
	$prefs->set('ratethisplaylistid', '');
	$prefs->set('ratethisplaylistrating', '');
	$prefs->set('status_batchratingplaylisttracks', 0);
}

sub exportRatingsToPlaylistFiles {
	if ($prefs->get('status_exportingtoplaylistfiles') == 1) {
		$log->warn('Export is already in progress, please wait for the previous export to finish');
		return;
	}
	$prefs->set('status_exportingtoplaylistfiles', 1);

	my $exportDir = $prefs->get('rlfolderpath');
	my $started = time();

	my $onlyratingsnotmatchtags = $prefs->get('onlyratingsnotmatchtags');
	my $exportRatingChange = $prefs->get('exportratingchange');
	my $exportTimeRange = $prefs->get('exporttimerange');
	my $exportTimeRangeString;
	if ($exportTimeRange) {
		my $exportTimeRangeOptions = {
					'0' => 'PLUGIN_RATINGSLIGHT_SETTINGS_EXPORT_ALL',
					'999' => 'PLUGIN_RATINGSLIGHT_SETTINGS_EXPORT_SINCELASTEXPORT',
					'2592000' => 'PLUGIN_RATINGSLIGHT_SETTINGS_EXPORT_LASTMONTH',
					'7948800' => 'PLUGIN_RATINGSLIGHT_SETTINGS_EXPORT_LAST3MONTHS',
					'15811200' => 'PLUGIN_RATINGSLIGHT_SETTINGS_EXPORT_LAST6MONTHS',
					'31536000' => 'PLUGIN_RATINGSLIGHT_SETTINGS_EXPORT_LAST12MONTHS',
		};
		$exportTimeRangeString = lc(string($exportTimeRangeOptions->{$exportTimeRange}));
		if ($exportTimeRange == 999) {
			my $lastExport = $prefs->get('lastexport');
			$exportTimeRange = $lastExport ? time() - floor($lastExport) : 0;
			$exportTimeRangeString .= " (".(strftime "%Y-%m-%d %H:%M:%S", localtime $lastExport).")" if $lastExport
		}
	}

	my $rating_keyword_prefix = $prefs->get('rating_keyword_prefix');
	my $rating_keyword_suffix = $prefs->get('rating_keyword_suffix');
	my $exportVL_id = $prefs->get('exportVL_id');
	main::DEBUGLOG && $log->is_debug && $log->debug('exportVL_id = '.Data::Dump::dump($exportVL_id));
	my $singleFile = $prefs->get('playlistexportsinglefile');

	my $dbh = Slim::Schema->dbh;
	my $exporttimestamp = strftime "%Y-%m-%d %H:%M:%S", localtime time;
	my $filename_timestamp = strftime "%Y%m%d-%H%M", localtime time;
	my $totaltrackcount = 0;
	my $rating100ScaleValueCeil = 0;
	my $rating100ScaleValueFloor = 0;
	my $initRating100ScaleValue = $prefs->get('playlistexportunrated') ? 0 : 10;
	my $unratedDone = $prefs->get('playlistexportunrated') ? 0 : 1;
	my $foundTracks = 0;

	for (my $rating100ScaleValue = $initRating100ScaleValue; $rating100ScaleValue <= 100; $rating100ScaleValue = $rating100ScaleValue + 10) {
		$rating100ScaleValueFloor = $rating100ScaleValue - 5 if $rating100ScaleValue;
		$rating100ScaleValueCeil = $rating100ScaleValue + 4;

		$unratedDone = 1 if $rating100ScaleValue && $rating100ScaleValue == 10;
		if ($singleFile && $unratedDone) {
			$rating100ScaleValueCeil = 100;
			$rating100ScaleValueFloor = 1;
		}

		my @bind_params = ();
		my $sql = 'select tracks.url, tracks.remote from tracks join tracks_persistent on tracks_persistent.urlmd5 = tracks.urlmd5';

		if ($exportVL_id) {
			$sql .= ' join library_track on library_track.track = tracks.id and library_track.library = ?';
			push @bind_params, $exportVL_id;
		}

		$sql .= ' where tracks.audio = 1';

		if ($rating100ScaleValue) {
			$sql .= ' and tracks_persistent.rating >= ? and tracks_persistent.rating <= ?';
			push @bind_params, $rating100ScaleValueFloor, $rating100ScaleValueCeil;
		} else {
			$sql .= ' and ifnull(tracks_persistent.rating, 0) = 0 and ifnull(tracks_persistent.prevRating, 0) > 0';
		}

		if ($exportTimeRange) {
			$sql .= ' and tracks_persistent.lastRated > ?';
			push @bind_params, floor(time()) - $exportTimeRange;
		}

		if ($exportRatingChange && $rating100ScaleValue) {
			$sql .= ' and ifnull(tracks_persistent.rating, 0) > ifnull(tracks_persistent.prevRating, 0)' if $exportRatingChange == 1;
			$sql .= ' and tracks_persistent.prevRating is not null and tracks_persistent.rating is not null and tracks_persistent.rating < tracks_persistent.prevRating' if $exportRatingChange == 2;
		}

		if ($onlyratingsnotmatchtags) {
			if ($prefs->get('filetagtype')) {
				# comment tags (filetagtype = 1)
				if ((!defined $rating_keyword_prefix || $rating_keyword_prefix eq '') && (!defined $rating_keyword_suffix || $rating_keyword_suffix eq '')) {
					$log->warn('Error: no rating keywords found.');
					$prefs->set('status_exportingtoplaylistfiles', 0);
					return;
				}
				my $ratingkeyword;
				if ($rating100ScaleValue) {
					$sql .= ' and tracks.urlmd5 in (select tracks.urlmd5 from tracks where not exists (select 1 from comments where comments.track = tracks.id and comments.value like ?))';
					$ratingkeyword = '%%'.$rating_keyword_prefix.($rating100ScaleValue/20).$rating_keyword_suffix.'%%';
				} else {
					$sql .= ' and tracks.urlmd5 in (select tracks.urlmd5 from tracks left join comments on comments.track = tracks.id where comments.value like ?)';
					$ratingkeyword = '%%'.$rating_keyword_prefix.'_'.$rating_keyword_suffix.'%%';
				}
				push @bind_params, $ratingkeyword;
			} else {
				# BPM tags (filetagtype = 0)
				if ($rating100ScaleValue) {
					$sql .= ' and tracks.urlmd5 in (select tracks.urlmd5 from tracks where (tracks.bpm != ? or tracks.bpm is null))';
					push @bind_params, $rating100ScaleValue;
				} else {
					$sql .= ' and tracks.urlmd5 in (select tracks.urlmd5 from tracks where ifnull(tracks.bpm, 0) > 0)';
				}
			}
		}

		main::DEBUGLOG && $log->is_debug && $log->debug('sql = '.Data::Dump::dump($sql));
		my $sth = $dbh->prepare($sql);
		$sth->execute(@bind_params);

		my ($trackURL, $trackRemote);
		$sth->bind_col(1, \$trackURL);
		$sth->bind_col(2, \$trackRemote);

		my @ratedTracks = ();
		while ($sth->fetch()) {
			push (@ratedTracks, {'url' => $trackURL, 'remote' => $trackRemote});
		}
		$sth->finish();

		my $trackcount = scalar(@ratedTracks);
		$totaltrackcount = $totaltrackcount + $trackcount;

		if ($trackcount > 0) {
			$foundTracks = 1;
			my $PLfilename = 'RL_Export_'.$filename_timestamp.'__UNrated__0_stars.m3u.txt';
			$PLfilename = 'RL_Export_'.$filename_timestamp.'__Rated__'.($rating100ScaleValue/20).(($rating100ScaleValue/20) == 1 ? '_star' : '_stars').'.m3u.txt' if $rating100ScaleValue;
			$PLfilename = 'RL_Export_'.$filename_timestamp.'__AllRatedTracks.m3u.txt' if $singleFile && $unratedDone;
			my $filename = catfile($exportDir, $PLfilename);
			my $output = FileHandle->new($filename, '>:utf8') or do {
				$log->error('Could not open '.$filename.' for writing. Does the RatingsLight folder exist? Does LMS have read/write permissions (755) for the (parent) folder?');
				$prefs->set('status_exportingtoplaylistfiles', 0);
				return;
			};
			print $output '#EXTM3U'."\n";
			print $output '# exported with the \'Ratings Light\' plugin ('.$exporttimestamp.")\n";
			if ((defined $exportVL_id) && ($exportVL_id ne '')) {
				my $exportVL_name = Slim::Music::VirtualLibraries->getNameForId($exportVL_id);
				print $output '# tracks from library (view): '.$exportVL_name."\n";
			}
			if ($singleFile) {
				print $output '# contains '.$trackcount.($trackcount == 1 ? ' rated track' : ' rated tracks')."\n\n";
			} else {
				if ($rating100ScaleValue) {
					print $output '# contains '.$trackcount.($trackcount == 1 ? ' track' : ' tracks').' rated '.(($rating100ScaleValue/20) == 1 ? ($rating100ScaleValue/20).' star' : ($rating100ScaleValue/20).' stars')."\n\n";
				} else {
					print $output '# contains '.$trackcount.' UNrated'.($trackcount == 1 ? ' track' : ' tracks')." rated 0 stars\n\n";
				}
			}
			if ($onlyratingsnotmatchtags || $exportTimeRange || $exportRatingChange) {
				print $output "# *** The following export filters were applied:\n";
				if ($onlyratingsnotmatchtags) {
					print $output "# *** - only tracks whose ratings differ from the rating value derived from their ".($prefs->get('filetagtype') ? "comment tag keywords" : "BPM tags")."\n";
				}
				if ($exportTimeRange) {
					print $output "# *** - only ".$exportTimeRangeString."\n";
				}
				if ($exportRatingChange) {
					print $output "# *** - only tracks with ".($exportRatingChange == 1 ? "increased" : "decreased")." ratings\n";
				}
			}
			print $output "\n\n";
			for my $ratedTrack (@ratedTracks) {
				my $ratedTrackURL = $ratedTrack->{'url'};

				my $ratedTrackURL_extURL = changeExportFilePath($ratedTrackURL, 1) if ($ratedTrack->{'remote'} != 1);
				print $output '#EXTURL:'.$ratedTrackURL_extURL."\n" if $ratedTrackURL_extURL && $ratedTrackURL_extURL ne '';

				my $ratedTrackPath = Slim::Utils::Unicode::utf8decode_locale(pathForItem($ratedTrackURL));
				$ratedTrackPath = changeExportFilePath($ratedTrackPath) if ($ratedTrack->{'remote'} != 1);

				print $output $ratedTrackPath."\n";
			}
			close $output;
		}
		last if $singleFile && $unratedDone;
	}

	main::DEBUGLOG && $log->is_debug && $log->debug('TOTAL number of tracks exported: '.$totaltrackcount);
	$prefs->set('lastexport', int(time())) if $foundTracks;
	$prefs->set('status_exportingtoplaylistfiles', 0);
	$prefs->set('exportVL_id', '');
	main::DEBUGLOG && $log->is_debug && $log->debug('Export completed after '.(time() - $started).' seconds.');
}

sub changeExportFilePath {
	my ($trackURL, $isEXTURL) = @_;
	my $exportbasefilepathmatrix = $prefs->get('exportbasefilepathmatrix');

	if (scalar @{$exportbasefilepathmatrix} > 0) {
		my $oldtrackURL = $trackURL;
		my $escaped_trackURL = escape($trackURL);
		my $exportextension = $prefs->get('exportextension');
		my $exportExtensionExceptionsString = $prefs->get('exportextensionexceptions');

		foreach my $thispath (@{$exportbasefilepathmatrix}) {
			my $lmsbasepath = $thispath->{'lmsbasepath'};
			main::DEBUGLOG && $log->is_debug && $log->debug("\n\n\nisEXTURL = ".Data::Dump::dump($isEXTURL));
			main::DEBUGLOG && $log->is_debug && $log->debug('trackURL = '.Data::Dump::dump($oldtrackURL));
			main::DEBUGLOG && $log->is_debug && $log->debug('escaped_trackURL = '.$escaped_trackURL);
			if ($isEXTURL) {
				$lmsbasepath =~ s/\\/\//isg;
				$escaped_trackURL =~ s/%2520/%20/isg;
			}
			main::DEBUGLOG && $log->is_debug && $log->debug('escaped_trackURL after EXTURL regex = '.$escaped_trackURL);

			my $escaped_lmsbasepath = escape($lmsbasepath);
			main::DEBUGLOG && $log->is_debug && $log->debug('escaped_lmsbasepath = '.$escaped_lmsbasepath);

			if (($escaped_trackURL =~ $escaped_lmsbasepath) && (defined ($thispath->{'substitutebasepath'})) && (($thispath->{'substitutebasepath'}) ne '')) {
				my $substitutebasepath = $thispath->{'substitutebasepath'};
				main::DEBUGLOG && $log->is_debug && $log->debug('substitutebasepath = '.$substitutebasepath);
				if ($isEXTURL) {
					$substitutebasepath =~ s/\\/\//isg;
				}
				my $escaped_substitutebasepath = escape($substitutebasepath);
				main::DEBUGLOG && $log->is_debug && $log->debug('escaped_substitutebasepath = '.$escaped_substitutebasepath);

				if (defined $exportextension && $exportextension ne '') {
					my ($LMSfileExtension) = $escaped_trackURL =~ /(\.[^.]*)$/;
					$LMSfileExtension =~ s/\.//s;
					main::DEBUGLOG && $log->is_debug && $log->debug("LMS file extension is '$LMSfileExtension'");

					# file extension replacement - exceptions
					my %extensionExceptionsHash;
					if (defined $exportExtensionExceptionsString && $exportExtensionExceptionsString ne '') {
						$exportExtensionExceptionsString =~ s/ //g;
						%extensionExceptionsHash = map {$_ => 1} (split /,/, lc($exportExtensionExceptionsString));
						main::DEBUGLOG && $log->is_debug && $log->debug('extensionExceptionsHash = '.Data::Dump::dump(\%extensionExceptionsHash));
					}

					if ((scalar keys %extensionExceptionsHash > 0) && $extensionExceptionsHash{lc($LMSfileExtension)}) {
						main::DEBUGLOG && $log->is_debug && $log->debug("The file extension '$LMSfileExtension' is not replaced because it is included in the list of exceptions.");
					} else {
						$escaped_trackURL =~ s/\.[^.]*$/\.$exportextension/isg;
					}
				}

				$escaped_trackURL =~ s/$escaped_lmsbasepath/$escaped_substitutebasepath/isg;
				main::DEBUGLOG && $log->is_debug && $log->debug('escaped_trackURL AFTER regex replacing = '.$escaped_trackURL);

				$trackURL = Encode::decode('utf8', unescape($escaped_trackURL));
				main::DEBUGLOG && $log->is_debug && $log->debug('UNescaped trackURL = '.$trackURL);

				if ($isEXTURL) {
					$trackURL =~ s/ /%20/isg;
				} else {
					$trackURL = Slim::Utils::Unicode::utf8decode_locale($trackURL);
				}
				main::INFOLOG && $log->is_info && $log->info('old url: '.$oldtrackURL."\nlmsbasepath = ".$lmsbasepath."\nsubstitutebasepath = ".$substitutebasepath."\nnew url = ".$trackURL);
			}
		}
	}
	return $trackURL;
}

sub initExportBaseFilePathMatrix {
	# get LMS music dirs
	my $lmsmusicdirs = getMusicDirs();
	my $exportbasefilepathmatrix = $prefs->get('exportbasefilepathmatrix');
	if (!defined $exportbasefilepathmatrix) {
		my $n = 0;
		foreach my $musicdir (@{$lmsmusicdirs}) {
			push(@{$exportbasefilepathmatrix}, {lmsbasepath => $musicdir, substitutebasepath => ''});
			$n++;
		}
		$prefs->set('exportbasefilepathmatrix', $exportbasefilepathmatrix);
	} else {
		# add new music dirs as options if not in list
		my @currentlmsbasefilepaths;
		foreach my $thispath (@{$exportbasefilepathmatrix}) {
			push (@currentlmsbasefilepaths, $thispath->{'lmsbasepath'});
		}

		my %seen;
		@seen{@currentlmsbasefilepaths} = ();

		foreach my $newdir (@{$lmsmusicdirs}) {
			push (@{$exportbasefilepathmatrix}, {lmsbasepath => $newdir, substitutebasepath => ''}) unless exists $seen{$newdir};
		}
		$prefs->set('exportbasefilepathmatrix', \@{$exportbasefilepathmatrix});
	}
}

sub setTaskTimer {
	main::DEBUGLOG && $log->is_debug && $log->debug('Killing existing timers for delayed tasks to prevent multiple calls');
	Slim::Utils::Timers::killOneTimer(undef, \&delayedTasks);
	main::DEBUGLOG && $log->is_debug && $log->debug('Scheduling delayed tasks');
	Slim::Utils::Timers::setTimer(undef, Time::HiRes::time() + $prefs->get('postscanscheduledelay'), \&delayedTasks);
}

sub delayedTasks {
	if (Slim::Music::Import->stillScanning) {
		main::DEBUGLOG && $log->is_debug && $log->debug('Scan in progress. Waiting for current scan to finish.');
		setTaskTimer();
	} else {
		main::DEBUGLOG && $log->is_debug && $log->debug('Starting delayed tasks');
		updatePersistentTable();
		Slim::Music::Info::clearFormatDisplayCache();
		refreshTitleFormats();
		syncVirtualLibraries();
		Slim::Utils::Timers::setTimer(undef, time() + 20, \&backupScheduler);
	}
}

sub adjustRatingsInDb {
	if ($prefs->get('status_adjustingratings') == 1) {
		$log->warn('RL is already adjusting ratings, please wait for the process to finish');
		return;
	}
	$prefs->set('status_adjustingratings', 1);
	my $started = time();
	my $dbh = Slim::Schema->dbh;
	my @ratedTracks = ();

	eval {
		my $sth = $dbh->prepare('select tracks.id, tracks_persistent.rating from tracks_persistent join tracks on tracks.urlmd5 = tracks_persistent.urlmd5 where ifnull(tracks_persistent.rating, 0) != 0');
		$sth->execute();
		my ($trackID, $trackRating);
		$sth->bind_col(1, \$trackID);
		$sth->bind_col(2, \$trackRating);
		while ($sth->fetch()) {
			push (@ratedTracks, {'id' => $trackID, 'rating' => $trackRating});
		}
		$sth->finish();
	};
	if ($@) {
		$log->error("Database error: $@");
	}

	my $adjustedCount = 0;
	if (scalar (@ratedTracks) > 0) {
		foreach my $thisTrack (@ratedTracks) {
			my $thisRating = $thisTrack->{'rating'};
			if (($thisRating % 10 != 0) || $thisRating > 100 || $thisRating < 0) { # rating value is not LMS standard
				$thisRating = adjustRating($thisRating);
				writeRatingToDB($thisTrack->{'id'}, undef, undef, undef, $thisRating, 1);
				$adjustedCount++;
			}
		}
	}

	$prefs->set('status_adjustingratings', 0);
	main::INFOLOG && $log->is_info && $log->info('Adjusted ratings of '.$adjustedCount.($adjustedCount == 1 ? ' track.' : ' tracks.')) if $adjustedCount;
	main::DEBUGLOG && $log->is_debug && $log->debug('Adjusting ratings completed after '.(time() - $started).' seconds.');
}


## backup, restore

sub backupScheduler {
	main::DEBUGLOG && $log->is_debug && $log->debug('Checking backup scheduler');
	main::DEBUGLOG && $log->is_debug && $log->debug('Killing backup timers');
	Slim::Utils::Timers::killTimers(undef, \&backupScheduler);

	if ($prefs->get('scheduledbackups')) {
		my $backuptime = $prefs->get('backuptime');
		my $day = $prefs->get('backup_lastday');
		if (!defined($day)) {
			$day = '';
		}
		main::DEBUGLOG && $log->is_debug && $log->debug('backup time = '.Data::Dump::dump($backuptime));
		main::DEBUGLOG && $log->is_debug && $log->debug('last backup day = '.Data::Dump::dump($day));

		if (defined($backuptime) && $backuptime ne '') {
			my $time = 0;
			$backuptime =~ s{
				^(0?[0-9]|1[0-9]|2[0-3]):([0-5][0-9])$
			}{
				$time = ($1 * 60 * 60) + ($2 * 60);
			}iegsx;
			my ($sec,$min,$hour,$mday,$mon,$year) = localtime(time);
			main::DEBUGLOG && $log->is_debug && $log->debug('local time = '.Data::Dump::dump(padnum($hour).':'.padnum($min).':'.padnum($sec).' -- '.padnum($mday).'.'.padnum($mon).'.'));

			my $currenttime = $hour * 60 * 60 + $min * 60;

			if (($day ne $mday) && $currenttime > $time) {
				if (Slim::Music::Import->stillScanning) {
					main::DEBUGLOG && $log->is_debug && $log->debug('Scan in progress. Postponing scheduled backup.');
				} else {
					main::DEBUGLOG && $log->is_debug && $log->debug('Starting scheduled backup');
					eval {
						createBackup();
					};
					if ($@) {
						$log->error("Scheduled backup failed: $@");
					}
					$prefs->set('backup_lastday',$mday);
				}
			} else {
				my $timeleft = $time - $currenttime;
				if ($day eq $mday) {
					$timeleft = $timeleft + 60 * 60 * 24;
				}
				main::DEBUGLOG && $log->is_debug && $log->debug(parse_duration($timeleft)." ($timeleft seconds) left until next scheduled backup time. The actual backup is created no later than 30 minutes after the set backup time.");
			}

			Slim::Utils::Timers::setTimer(undef, time() + 1800, \&backupScheduler);
		}
	}
}

sub restoreFromBackup {
	if (Slim::Music::Import->stillScanning) {
		main::DEBUGLOG && $log->is_debug && $log->debug('Access to rating values blocked until library scan is completed');
		return;
	}
	if ($prefs->get('status_backuprestore')) {
		$log->warn('A restore is already in progress, please wait for it to finish');
		return;
	}

	@unmatchedTrackURLs = ();
	%restoredLastRated = ();
	$prefs->set('status_backuprestore', 2);
	$prefs->set('backuprestoreprogresspercentage', 0);
	$prefs->set('backuprestoreresult', 0);
	$restoreCount = 0;
	$restoreErrors = 0;
	$unidentifiableCount = 0;
	$unmatchedCount = 0;
	$restoreProcessedCount = 0;
	$backupSourceOS = undef;
	$backupSourceCodepage = undef;
	$preferCodepageFirst = 0;
	if ($backupFH) {
		close($backupFH);
		$backupFH = undef;
	}
	$opened = 0;
	$backupParserNB = undef;
	$backupParser = undef;
	$restorestarted = time();
	my $restorefile = $prefs->get('restorefile');

	if ($restorefile) {
		clearAllRatings(1) if $prefs->get('clearallbeforerestore');
		main::INFOLOG && $log->is_info && $log->info('Starting restore from backup file');
		$restoreTotalCount = _getRLBackupTrackCount($restorefile);
		($backupSourceOS, $backupSourceCodepage) = _getRLBackupSourceInfo($restorefile);
		my $currentOSDetails = Slim::Utils::OSDetect::details();
		$preferCodepageFirst = (defined $backupSourceOS && $backupSourceOS eq 'Windows' && ($currentOSDetails->{'os'} || '') ne 'Windows') ? 1 : 0;
		initRestore();
		Slim::Utils::Scheduler::add_task(\&restoreScanFunction);
	} else {
		$log->error('Error: No backup file specified');
		$prefs->set('backuprestoreresult', 4);
		$prefs->set('status_backuprestore', 0);
	}
}

sub _getRLBackupSourceInfo {
	my $xmlFile = shift;
	my ($sourceOS, $sourceCodepage);

	open(my $fh, '<', $xmlFile) or do {
		$log->warn("Could not open backup file to detect its source OS: $xmlFile ($!)");
		return (undef, undef);
	};
	for (1..15) {
		my $line = <$fh>;
		last unless defined $line;
		if ($line =~ /<backupos>(.*?)<\/backupos>/) {
			$sourceOS = $1 || undef;
		}
		if ($line =~ /<backupcodepage>(.*?)<\/backupcodepage>/) {
			$sourceCodepage = $1 || undef;
		}
		last if defined $sourceOS && defined $sourceCodepage;
	}
	close($fh);

	main::INFOLOG && $log->is_info && $log->info('Backup source OS: '.($sourceOS || 'unknown (pre-dates this field)').', codepage: '.($sourceCodepage || 'n/a'));

	return ($sourceOS, $sourceCodepage);
}

sub _getRLBackupTrackCount {
	my $xmlFile = shift;
	my $count;

	open(my $fh, '<', $xmlFile) or return 0;
	for (1..15) {
		my $line = <$fh>;
		last unless defined $line;
		if ($line =~ /<trackcount>(\d+)<\/trackcount>/) {
			$count = $1;
			last;
		}
	}
	close($fh);

	if (!defined $count) {
		main::DEBUGLOG && $log->is_debug && $log->debug('No trackcount element found in backup file - falling back to counting <track> occurrences (older backup format)');
		open(my $fh2, '<', $xmlFile) or return 0;
		$count = 0;
		while (my $line = <$fh2>) {
			my $matches = () = $line =~ /<track>/g;
			$count += $matches;
		}
		close($fh2);
	}

	return $count || 0;
}

sub hasValidBackupRootElement {
	my ($file, @rootElements) = @_;
	return 0 unless $file && -f $file;

	open(my $fh, '<', $file) or return 0;
	my $found = 0;
	for (1..10) {
		my $line = <$fh>;
		last unless defined $line;
		for my $rootElement (@rootElements) {
			if ($line =~ /<\Q$rootElement\E[\s>]/) {
				$found = 1;
				last;
			}
		}
		last if $found;
	}
	close($fh);

	return $found;
}

sub initRestore {
	if (defined($backupParserNB)) {
		eval {$backupParserNB->parse_done};
		$backupParserNB = undef;
	}
	$backupParser = XML::Parser->new(
		'ErrorContext' => 2,
		'ProtocolEncoding' => 'UTF-8',
		'NoExpand' => 1,
		'NoLWP' => 1,
		'Handlers' => {
			'Start' => \&handleStartElement,
			'Char' => \&handleCharElement,
			'End' => \&handleEndElement,
		},
	);
}

sub restoreScanFunction {
	my $restorefile = $prefs->get('restorefile');
	if ($opened != 1) {
		open($backupFH, '<', $restorefile) || do {
			$log->error('Couldn\'t open backup file: '.$restorefile);
			$prefs->set('backuprestoreresult', 4);
			$prefs->set('status_backuprestore', 0);
			return 0;
		};
		$opened = 1;
		$inTrack = 0;
		$inValue = 0;
		$restoreDone = 0;
		%restoreitem = ();
		$currentKey = undef;

		if (defined $backupParser) {
			$backupParserNB = $backupParser->parse_start();
		} else {
			$log->warn('No backupParser was defined!');
		}
	}

	if (defined $backupParserNB) {
		my ($line, $reachedEOF);
		{
			local $/ = '>';
			for (my $i = 0; $i < 25;) {
				my $singleLine = <$backupFH>;
				if (defined($singleLine)) {
					$line .= $singleLine;
					if ($singleLine =~ /(<\/track>)$/) {
						$i++;
					}
				} else {
					last;
				}
			}
			$reachedEOF = eof($backupFH);
		}
		$line //= '';
		$line =~ s/&#(\d*);/escape(chr($1))/ge;
		eval { $backupParserNB->parse_more($line) };
		if ($@) {
			$log->error("Error parsing backup file: $@");
			$restoreErrors++;
			doneScanning();
			return 0;
		}
		if ($restoreDone) {
			doneScanning();
			return 0;
		}
		if ($reachedEOF) {
			$log->error('Backup file ended unexpectedly before the closing </RatingsLight> tag was found - the file may be incomplete, corrupted, or not a valid backup file.');
			$restoreErrors++;
			doneScanning();
			return 0;
		}
		return 1;
	}

	$log->warn('No backupParserNB defined!');
	$prefs->set('backuprestoreresult', 4);
	$prefs->set('status_backuprestore', 0);
	return 0;
}

sub doneScanning {
	if (defined $backupParserNB) {
		eval {$backupParserNB->parse_done};
	}

	$backupParserNB = undef;
	$backupParser = undef;
	$opened = 0;
	if ($backupFH) {
		close($backupFH);
		$backupFH = undef;
	}

	my $skippedCount = $unidentifiableCount + $unmatchedCount;
	my $elapsedSeconds = time() - $restorestarted;
	my $itemsWord = $restoreCount == 1 ? 'track' : 'tracks';
	my $wikiURL = 'https://github.com/AF-1/sobras/wiki/Restoring-backups-across-operating-systems';

	if ($restoreErrors) {
		my $errorMsg = "Rating restore completed after $elapsedSeconds seconds with errors. Restored $restoreCount $itemsWord, $restoreErrors item(s) failed to import due to a parsing or database error";
		$errorMsg .= " and $skippedCount item(s) were skipped (unmatched or unidentifiable)" if $skippedCount;
		$errorMsg .= " - check the server log for details. More info: $wikiURL\n\n";
		$log->error($errorMsg);
	} elsif ($skippedCount) {
		if (!$restoreCount) {
			$log->error("Rating restore matched 0 of $restoreTotalCount track(s) in the backup to a track in the current library - nothing was restored.");
		}
		if ($unidentifiableCount) {
			$log->error("Rating restore: $unidentifiableCount of $restoreTotalCount track(s) had no usable identifier (no urlmd5, url or musicbrainz id) in the backup entry itself and were skipped - this usually indicates a corrupted or unusually old backup file. Enable INFO level logging before the next restore for a per-track list.");
		}
		if ($unmatchedCount) {
			writeUnmatchedTracksToFile();
			$log->error("Rating restore: $unmatchedCount of $restoreTotalCount track(s) had a valid identifier in the backup but no matching track was found in the current library and those values were skipped - this can happen if those tracks were since deleted, moved or renamed. See RL_Restore-Unmatched-Tracks.txt in the RatingsLight folder for the full list.");
		}
		$log->error("Rating restore completed after $elapsedSeconds seconds with $skippedCount of $restoreTotalCount track(s) skipped. More info: $wikiURL\n\n");
	} else {
		main::INFOLOG && $log->is_info && $log->info("Rating restore completed after $elapsedSeconds seconds. Restored $restoreCount $itemsWord.\n\n");
	}
	@unmatchedTrackURLs = ();

	$prefs->set('isTSlegacyBackupFile', 0);
	$prefs->set('backuprestoreprogresspercentage', 100);
	$prefs->set('backuprestoreresult', ($restoreErrors > 0 || ($skippedCount && !$restoreCount)) ? 4 : ($skippedCount ? 5 : 3));
	$prefs->set('restorefile', '');
	$prefs->set('status_backuprestore', 0);
	refreshAll();
}

sub handleStartElement {
	my ($p, $element) = @_;

	if ($inTrack) {
		$currentKey = $element;
		$inValue = 1;
		$restoreitem{$currentKey} = '';
	}
	if ($element eq 'track') {
		$inTrack = 1;
	}
	if ($element eq 'TrackStat') {
		$prefs->set('isTSlegacyBackupFile', 1);
		main::DEBUGLOG && $log->is_debug && $log->debug('is TS legacy backup file');
	}
}

sub handleCharElement {
	my ($p, $value) = @_;

	if ($inValue && $currentKey) {
		$restoreitem{$currentKey} .= $value;
	}
}

sub handleEndElement {
	my ($p, $element) = @_;
	$inValue = 0;
	my $isTSlegacyBackupFile = $prefs->get('isTSlegacyBackupFile');
	my $selectiverestore = $prefs->get('selectiverestore');

	if ($inTrack && $element eq 'track') {
		$inTrack = 0;

		my $curTrack = \%restoreitem;
		my $isRemote = $isTSlegacyBackupFile ? undef : $curTrack->{'remote'};
		my $fullTrackURLraw = $curTrack->{'url'};
		my $relTrackURLraw = $isTSlegacyBackupFile ? undef : $curTrack->{'relurl'};
		my $backupTrackURLmd5 = $isTSlegacyBackupFile ? undef : $curTrack->{'urlmd5'};
		my $backupTrackMBID = $isTSlegacyBackupFile ? $curTrack->{'musicbrainzId'} : $curTrack->{'musicbrainzid'};
		my $rating100ScaleValue = (!defined($curTrack->{'rating'}) || $curTrack->{'rating'} eq '' || $curTrack->{'rating'} !~ /^\d+$/) ? undef : $curTrack->{'rating'} + 0;
		my $lastRatedValue = toIntTimestamp($curTrack->{'lastRated'});
		my $previousRatingValue = (!defined($curTrack->{'prevRating'}) || $curTrack->{'prevRating'} eq '' || $curTrack->{'prevRating'} !~ /^\d+$/) ? undef : $curTrack->{'prevRating'} + 0;

		if (($selectiverestore == 0 || $isTSlegacyBackupFile) || ($selectiverestore == 1 && !$isRemote) || ($selectiverestore == 2 && $isRemote)) {

			if (defined($rating100ScaleValue) || defined($lastRatedValue)) {
				my $fullTrackURL = Encode::decode('utf8', unescape($fullTrackURLraw));

				# encode_locale() matches whatever byte encoding this LMS instance itself used when it scanned local files (UTF-8 on Linux/macOS, the active ANSI codepage on Windows)
				# falls back to plain UTF-8 encoding on LMS versions that lack this function
				my $encodeForLocalPath = Slim::Utils::Unicode->can('encode_locale') ? \&Slim::Utils::Unicode::encode_locale : sub { return Encode::encode('utf8', $_[0]); };

				# a Windows source backup names its own codepage; without that field, still try the common Western default
				# unless the source is positively known to be non-Windows (Darwin/Linux)
				my $sourceCodepage = $backupSourceCodepage || ((!defined $backupSourceOS || $backupSourceOS eq 'Windows') ? 'cp1252' : undef);

				# builds NFC and NFD variants from already-decoded text, re-encoded for this machine's locale;
				# $isFullURL also runs the result back through fileURLFromPath/pathFromFileURL for full URLs
				my $buildNfcNfdVariants = sub {
					my ($decodedText, $isFullURL) = @_;
					return (undef, undef) unless defined $decodedText;
					my $nfc = $encodeForLocalPath->(Unicode::Normalize::NFC($decodedText));
					my $nfd = $encodeForLocalPath->(Unicode::Normalize::NFD($decodedText));
					if ($isFullURL && Slim::Music::Info::isFileURL($nfc)) {
						$nfc = Slim::Utils::Misc::fileURLFromPath(Slim::Utils::Misc::pathFromFileURL($nfc));
						$nfd = Slim::Utils::Misc::fileURLFromPath(Slim::Utils::Misc::pathFromFileURL($nfd));
					}
					return ($nfc, $nfd);
				};

				my ($fullTrackURLnfc, $fullTrackURLnfd, $fullTrackURLcpNfc, $fullTrackURLcpNfd);
				if ($fullTrackURLraw) {
					my $fullTrackURLrawBytes = unescape(unescape($fullTrackURLraw));

					($fullTrackURLnfc, $fullTrackURLnfd) = $buildNfcNfdVariants->(Encode::decode('utf8', $fullTrackURLrawBytes), 1);

					# a Windows source may have written its own file:// URL using the active ANSI codepage instead of UTF-8 (e.g. a single 0xE3 byte for one accented character)
					# decode with that codepage instead of UTF-8, then build the same NFC/NFD variants as above
					if ($sourceCodepage) {
						my $fullTrackURLcpDecoded = eval { Encode::decode($sourceCodepage, $fullTrackURLrawBytes) };
						main::DEBUGLOG && $log->is_debug && $log->debug("Could not decode full track URL as $sourceCodepage: $@") if $@;
						($fullTrackURLcpNfc, $fullTrackURLcpNfd) = $buildNfcNfdVariants->($fullTrackURLcpDecoded, 1) if defined $fullTrackURLcpDecoded;
					}
				}

				my ($relTrackURL, $relTrackURLnfc, $relTrackURLnfd, $relTrackURLcpNfc, $relTrackURLcpNfd);
				if ($relTrackURLraw) {
					$relTrackURL = Encode::decode('utf8', unescape($relTrackURLraw));
					$relTrackURL =~ s/^\.\///;

					# second unescape pass fully resolves double-encoded backup entries down to raw bytes
					# NFC/NFD-normalizes to cover both migration directions (macOS decomposes, most other filesystems compose)
					# re-encoded for this machine's locale for a consistent fileURLFromPath() call
					my $relTrackURLrawBytes = unescape(unescape($relTrackURLraw));
					my $relTrackURLdecoded = Encode::decode('utf8', $relTrackURLrawBytes);
					$relTrackURLdecoded =~ s/^\.\///;

					($relTrackURLnfc, $relTrackURLnfd) = $buildNfcNfdVariants->($relTrackURLdecoded, 0);

					# same Windows-codepage fallback as above, applied to the relative path
					if ($sourceCodepage) {
						my $relTrackURLcpDecoded = eval { Encode::decode($sourceCodepage, $relTrackURLrawBytes) };
						main::DEBUGLOG && $log->is_debug && $log->debug("Could not decode relative track URL as $sourceCodepage: $@") if $@;
						if (defined $relTrackURLcpDecoded) {
							$relTrackURLcpDecoded =~ s/^\.\///;
							($relTrackURLcpNfc, $relTrackURLcpNfd) = $buildNfcNfdVariants->($relTrackURLcpDecoded, 0);
						}
					}
				}

				# build every plausible current URL for this track (the full backup URL + one reconstruction per configured media folder for local tracks) and check them against the tracks_persistent table
				my @candidateURLs;
				my %seenFullURL;
				for my $candidate ($preferCodepageFirst ? ($fullTrackURLcpNfc, $fullTrackURLcpNfd, $fullTrackURL, $fullTrackURLnfc, $fullTrackURLnfd) : ($fullTrackURL, $fullTrackURLnfc, $fullTrackURLnfd, $fullTrackURLcpNfc, $fullTrackURLcpNfd)) {
					next unless $candidate;
					next if $seenFullURL{$candidate}++;
					push @candidateURLs, $candidate;
				}

				if (!($isRemote && $isRemote == 1) && $relTrackURL) {
					my $lmsmusicdirs = getMusicDirs();
					my $dirSep = File::Spec->canonpath("/");
					my %seenRawRelPath;
					my @rawRelPathVariants;
					for my $relPath ($preferCodepageFirst ? ($relTrackURLcpNfc, $relTrackURLcpNfd, $relTrackURLnfc, $relTrackURLnfd) : ($relTrackURLnfc, $relTrackURLnfd, $relTrackURLcpNfc, $relTrackURLcpNfd)) {
						next unless $relPath;
						next if $seenRawRelPath{$relPath}++;
						push @rawRelPathVariants, $relPath;
					}
					foreach my $mediaDir (@{$lmsmusicdirs}) {
						if ($preferCodepageFirst) {
							push @candidateURLs, map { Slim::Utils::Misc::fileURLFromPath($mediaDir.$dirSep.$_) } @rawRelPathVariants;
							push @candidateURLs, Slim::Utils::Misc::fileURLFromPath($mediaDir.$dirSep).$relTrackURL;
						} else {
							push @candidateURLs, Slim::Utils::Misc::fileURLFromPath($mediaDir.$dirSep).$relTrackURL;
							push @candidateURLs, map { Slim::Utils::Misc::fileURLFromPath($mediaDir.$dirSep.$_) } @rawRelPathVariants;
						}
					}
				}
				main::DEBUGLOG && $log->is_debug && $log->debug('Candidate URLs for this track: '.Data::Dump::dump(\@candidateURLs));

				my @urlmd5Candidates;
				push @urlmd5Candidates, $backupTrackURLmd5 if $backupTrackURLmd5;
				for my $candidateURL (@candidateURLs) {
					my $freshUrlmd5 = md5_hex($candidateURL);
					push @urlmd5Candidates, $freshUrlmd5 unless grep { $_ eq $freshUrlmd5 } @urlmd5Candidates;
				}

				if (!@urlmd5Candidates && !$backupTrackMBID) {
					$unidentifiableCount++;
					main::INFOLOG && $log->is_info && $log->info("No valid urlmd5, url or musicbrainz id for this track - can't restore values. Backup URL was: ".Data::Dump::dump($fullTrackURL));
				} else {
					main::DEBUGLOG && $log->is_debug && $log->debug("Setting rating ".($rating100ScaleValue // 'NULL')." for track: ".Data::Dump::dump($fullTrackURL));
					my $dbh = Slim::Schema->dbh;
					my $updated = 0;

					for my $urlmd5Candidate (@urlmd5Candidates) {
						if ($urlmd5Candidate !~ /^[a-f0-9]{32}$/i) {
							$log->error("Invalid urlmd5 in backup file, skipping candidate: $urlmd5Candidate");
							next;
						}
						# an entry restored earlier in this run with a newer lastRated wins
						if (defined $restoredLastRated{$urlmd5Candidate} && $restoredLastRated{$urlmd5Candidate} > ($lastRatedValue // 0)) {
							$updated = 1;
							last;
						}
						# only match rows of tracks that exist in the current library, not orphans left over from before a rescan
						my $rowsAffected = eval { $dbh->do('update tracks_persistent set rating = ?, lastRated = ?, prevRating = ? where urlmd5 = ? and exists (select 1 from tracks where tracks.urlmd5 = tracks_persistent.urlmd5)', undef, $rating100ScaleValue, $lastRatedValue, $previousRatingValue, $urlmd5Candidate) };
						if ($@) {
							$log->error("Database error: $@");
							$restoreErrors++;
							next;
						}
						if ($rowsAffected && $rowsAffected > 0) {
							$updated = 1;
							$restoreCount++ unless exists $restoredLastRated{$urlmd5Candidate};
							$restoredLastRated{$urlmd5Candidate} = $lastRatedValue // 0;
							last;
						}
					}

					if (!$updated && $backupTrackMBID) {
						if ($backupTrackMBID !~ /^[a-zA-Z0-9\-]+$/) {
							$log->error("Invalid MBID in backup file, skipping track: $backupTrackMBID");
						} else {
							my $rowsAffected = eval { $dbh->do('update tracks_persistent set rating = ?, lastRated = ?, prevRating = ? where musicbrainz_id = ?', undef, $rating100ScaleValue, $lastRatedValue, $previousRatingValue, $backupTrackMBID) };
							if ($@) {
								$log->error("Database error: $@");
								$restoreErrors++;
							} elsif ($rowsAffected && $rowsAffected > 0) {
								$updated = 1;
								$restoreCount++;
							}
						}
					}

					unless ($updated) {
						$unmatchedCount++;
						push @unmatchedTrackURLs, $fullTrackURL || '(no URL in backup entry)';
						main::DEBUGLOG && $log->is_debug && $log->debug("Could not find a matching track in the current library for this track - tried urlmd5 candidates: ".Data::Dump::dump(\@urlmd5Candidates)." ## musicbrainz id: ".Data::Dump::dump($backupTrackMBID)." ## backup URL was: ".Data::Dump::dump($fullTrackURL));
					}
				}
			}
		}

		$restoreProcessedCount++;
		if ($restoreTotalCount) {
			$prefs->set('backuprestoreprogresspercentage', sprintf("%.0f", ($restoreProcessedCount / $restoreTotalCount) * 100));
		}
		%restoreitem = ();
	}

	if ($element eq 'RatingsLight' || $element eq 'TrackStat') {
		$restoreDone = 1;
	}
}


## virtual libraries

sub getRatedVLdefinitions {
	my $showratedtracksmenus = $prefs->get('showratedtracksmenus');
	return [] unless $showratedtracksmenus && $showratedtracksmenus > 0;

	# check if there's a valid source virtual library
	my $sourceVLid = $prefs->get('browsemenus_sourceVL_id');
	my $hasSourceVL = (defined($sourceVLid) && $sourceVLid ne '') ? 1 : 0;
	if ($hasSourceVL && !Slim::Music::VirtualLibraries->getRealId($sourceVLid)) {
		# source library not available (yet): create no libraries for now
		main::INFOLOG && $log->is_info && $log->info("Source library '".$sourceVLid."' is not available. No libraries will be created for now.");
		return [];
	}
	my $sourceVLname = getSourceVLsuffix();

	my $sqlStart = "insert or ignore into library_track (library, track) select '%s', tracks.id ";
	my $sqlFrom = 'from tracks join tracks_persistent tracks_persistent on tracks_persistent.urlmd5 = tracks.urlmd5 and tracks_persistent.rating ';
	my $sqlSourceVL = ' join library_track on library_track.track = tracks.id and library_track.library = ?';

	my @libraries = ();
	my $addLibrary = sub {
		my ($id, $name, $ratingCondition, @params) = @_;
		my $sqlBody = $sqlFrom.$ratingCondition.($hasSourceVL ? $sqlSourceVL : '');
		push @params, $sourceVLid if $hasSourceVL;
		push @libraries, {
			id => $id,
			name => $name.$sourceVLname,
			sql => $sqlStart.$sqlBody.' group by tracks.id',
			quickcount => 'select 1 '.$sqlBody.' limit 1',
			params => \@params,
		};
	};

	if ($showratedtracksmenus < 4) {
		if ($showratedtracksmenus == 1 || $showratedtracksmenus == 3) {
			$addLibrary->('RATINGSLIGHT_RATED', string('PLUGIN_RATINGSLIGHT_VLNAME_RATEDTRACKS'), '> 0');
		}
		if ($showratedtracksmenus >= 2) {
			$addLibrary->('RATINGSLIGHT_TOPRATED', string('PLUGIN_RATINGSLIGHT_VLNAME_TOPRATEDTRACKS'), '>= ?', $prefs->get('topratedminrating'));
		}
	}

	# libraries for exact rating values
	if ($showratedtracksmenus >= 4) {
		for (my $i = 10; $i <= 100; $i += 10) {
			next if ($showratedtracksmenus < 5 && $i % 20);
			my $ratingMin = $i - ($showratedtracksmenus == 5 ? 5 : 10);
			my $ratingMax = $i + ($showratedtracksmenus == 5 ? 4 : 9);
			my $name = string('PLUGIN_RATINGSLIGHT_VLNAME_TRACKSRATED').' '.($i/20).' '.($i == 20 ? string('PLUGIN_RATINGSLIGHT_STAR') : string('PLUGIN_RATINGSLIGHT_STARS'));
			$addLibrary->('RATINGSLIGHT_EXACTRATING'.$i, $name, '>= ? and tracks_persistent.rating <= ?', $ratingMin, $ratingMax);
		}
	}
	return \@libraries;
}

sub rebuildVirtualLibrary {
	my $libraryID = shift;
	return 1 if eval { Slim::Music::VirtualLibraries->rebuild($libraryID); 1 };
	main::INFOLOG && $log->is_info && $log->info("Rebuild of library '".$libraryID."' failed. Will try again later.");
	# LMS leaves its progress handler installed if a rebuild fails
	eval { Slim::Schema->dbh->sqlite_progress_handler(0, undef) };
	return 0;
}

sub syncVirtualLibraries {
	my $showratedtracksmenus = $prefs->get('showratedtracksmenus') || 0;
	return unless $showratedtracksmenus > 0 || scalar(keys %vlSignatures);
	return if $syncRunning;

	if (Slim::Music::Import->stillScanning) {
		main::DEBUGLOG && $log->is_debug && $log->debug('Scan in progress. Virtual libraries will be synced after the scan.');
		return;
	}
	local $syncRunning = 1;
	$sourceVLfingerprint = getSourceVLfingerprint(getActiveSourceVLid());

	my $started = time();
	my $definitions = getRatedVLdefinitions();
	my %wanted = map {$_->{id} => 1} @{$definitions};
	my $failedCount = 0;

	# unregister libraries that are no longer wanted
	foreach my $id (grep {!$wanted{$_}} sort keys %vlSignatures) {
		Slim::Music::VirtualLibraries->unregisterLibrary($id);
		delete $vlSignatures{$id};
	}

	foreach my $library (@{$definitions}) {
		my $id = $library->{id};
		my $signature = join("\n", $library->{name}, $library->{sql}, @{$library->{params}});
		my $library_id = Slim::Music::VirtualLibraries->getRealId($id);

		if ($library_id && defined($vlSignatures{$id}) && $vlSignatures{$id} eq $signature) {
			# same definition rebuild only and unregister if the library has become empty
			if (!rebuildVirtualLibrary($library_id)) {
				$failedCount++;
				Slim::Music::VirtualLibraries->unregisterLibrary($id, 1);
				delete $vlSignatures{$id};
				next;
			}
			my $trackCount = Slim::Music::VirtualLibraries->getTrackCount($library_id) || 0;
			main::DEBUGLOG && $log->is_debug && $log->debug("Track count for library '".$library_id."' = ".$trackCount);
			if ($trackCount == 0) {
				main::DEBUGLOG && $log->is_debug && $log->debug("Unregistering vlib '".$library_id."' because it has 0 tracks.");
				Slim::Music::VirtualLibraries->unregisterLibrary($id);
				delete $vlSignatures{$id};
			}
			next;
		}

		# new or changed definition register (again) unless the library would be empty
		my $hasTracks = quickCountSQL($library->{quickcount}, @{$library->{params}}) != 0 ? 1 : 0;
		if ($library_id) {
			# keep the players' library view if the library is registered again below
			Slim::Music::VirtualLibraries->unregisterLibrary($id, $hasTracks);
			delete $vlSignatures{$id};
		}
		next unless $hasTracks;

		my $registered = eval {
			Slim::Music::VirtualLibraries->registerLibrary({
				id => $id,
				name => $library->{name},
				sql => [$library->{sql}, map { [undef, $_] } @{$library->{params}}],
			});
		};
		# LMS skips its initial build if library_track still holds rows from an earlier session
		if ($registered && rebuildVirtualLibrary($registered)) {
			$vlSignatures{$id} = $signature;
		} else {
			# remove the incomplete library. The retry creates it again
			$failedCount++;
			eval { Slim::Schema->dbh->sqlite_progress_handler(0, undef) } unless $registered;
			Slim::Music::VirtualLibraries->unregisterLibrary($id, 1);
		}
	}

	main::INFOLOG && $log->is_info && $log->info('Sync of virtual libraries completed after '.(time() - $started).' seconds.');
	if ($showratedtracksmenus > 0) {
		initVLmenus();
	} else {
		Slim::Menu::BrowseLibrary->deregisterNode('RatingsLightRatedTracksMenuFolder');
	}

	if (!$failedCount) {
		$syncRetries = 0;
	} elsif (++$syncRetries <= 3) {
		Slim::Utils::Timers::killTimers(undef, \&syncVirtualLibraries);
		Slim::Utils::Timers::setTimer(undef, Time::HiRes::time() + 30, \&syncVirtualLibraries);
	} else {
		$log->warn('Could not build all virtual libraries. They will be built again after the next rating change or scan.');
		$syncRetries = 0;
	}
}

sub getSourceVLsuffix {
	my $sourceVLid = $prefs->get('browsemenus_sourceVL_id');
	return '' unless defined($sourceVLid) && $sourceVLid ne '';
	my $sourceVLname = Slim::Music::VirtualLibraries->getNameForId($sourceVLid);
	return (defined($sourceVLname) && $sourceVLname ne '') ? ' ('.string('PLUGIN_RATINGSLIGHT_LIBVIEW').': '.$sourceVLname.')' : '';
}

sub getActiveSourceVLid {
	my $sourceVLid = $prefs->get('browsemenus_sourceVL_id');
	return ($prefs->get('showratedtracksmenus') && defined($sourceVLid) && $sourceVLid ne '') ? $sourceVLid : undef;
}

sub getSourceVLfingerprint {
	my $sourceVLid = shift;
	return '' unless defined($sourceVLid) && $sourceVLid ne '';
	my $libraryID = Slim::Music::VirtualLibraries->getRealId($sourceVLid);
	return 'unavailable' unless $libraryID;
	my $fingerprint = '';
	eval {
		my $sth = Slim::Schema->dbh->prepare_cached('select count(*), ifnull(sum(track), 0), ifnull(sum((track * track) % 4294967291), 0) from library_track where library = ?');
		$sth->execute($libraryID);
		$fingerprint = join(':', $sth->fetchrow_array);
		$sth->finish();
	};
	if ($@) {
		$log->error("Database error in getSourceVLfingerprint: $@");
	}
	return $fingerprint;
}

sub libraryChangedCB {
	return unless defined(getActiveSourceVLid());
	# idle processing is off during server startup, so libraries can be rebuilt right away without interfering with other plugins
	return checkSourceVLchange() if $main::inInit;
	Slim::Utils::Timers::killTimers(undef, \&checkSourceVLchange);
	Slim::Utils::Timers::setTimer(undef, Time::HiRes::time() + 3, \&checkSourceVLchange);
}

sub checkSourceVLchange {
	my $sourceVLid = getActiveSourceVLid();
	return unless defined($sourceVLid);
	return if getSourceVLfingerprint($sourceVLid) eq $sourceVLfingerprint;
	main::DEBUGLOG && $log->is_debug && $log->debug('Source library has changed. Syncing libraries.');
	syncVirtualLibraries();
}

sub initVLibsTimer {
	main::DEBUGLOG && $log->is_debug && $log->debug('Killing existing timers to prevent multiple calls');
	Slim::Utils::Timers::killTimers(undef, \&syncVirtualLibraries);
	Slim::Utils::Timers::setTimer(undef, Time::HiRes::time() + 0.5, \&syncVirtualLibraries);
}


sub initVLmenusTimer {
	Slim::Utils::Timers::killTimers(undef, \&initVLmenus);
	Slim::Utils::Timers::setTimer(undef, Time::HiRes::time() + 0.5, \&initVLmenus);
}

sub initVLmenus {
	my $started = time();
	my $showratedtracksmenus = $prefs->get('showratedtracksmenus');
	my $browsemenus_sourceVL_name = getSourceVLsuffix();

	Slim::Menu::BrowseLibrary->deregisterNode('RatingsLightRatedTracksMenuFolder');

	if ($showratedtracksmenus && ($prefs->get('browsemenus_artists') || $prefs->get('browsemenus_albums') || $prefs->get('browsemenus_genres') || $prefs->get('browsemenus_tracks'))) {
		# menu types in display order. A group below provides one name, id and offset for each of them
		my @menuTypes = (
			{pref => 'browsemenus_artists', icon => 'artists', feed => \&Slim::Menu::BrowseLibrary::_artists},
			{pref => 'browsemenus_albums', icon => 'albums', feed => \&Slim::Menu::BrowseLibrary::_albums},
			{pref => 'browsemenus_genres', icon => 'genres', feed => \&Slim::Menu::BrowseLibrary::_genres},
			{pref => 'browsemenus_tracks', icon => 'playlists', feed => \&Slim::Menu::BrowseLibrary::_tracks},
		);

		Slim::Menu::BrowseLibrary->registerNode({
			type => 'link',
			name => 'PLUGIN_RATINGSLIGHT_MENUS_RATED_TRACKS_MENU_FOLDER',
			id => 'RatingsLightRatedTracksMenuFolder',
			feed => sub {
				my ($client, $cb) = @_;
				my @groups = ();

				if ($showratedtracksmenus < 4) {
					if ($showratedtracksmenus == 1 || $showratedtracksmenus == 3) {
						push @groups, {
							library => 'RATINGSLIGHT_RATED',
							translate => 1,
							names => ['PLUGIN_RATINGSLIGHT_MENUS_ARTISTMENU_RATED', 'PLUGIN_RATINGSLIGHT_MENUS_ALBUMMENU_RATED', 'PLUGIN_RATINGSLIGHT_MENUS_GENREMENU_RATED', 'PLUGIN_RATINGSLIGHT_MENUS_TRACKSMENU_RATED'],
							ids => ['RL_RATED_BROWSEMENU_ARTISTS', 'RL_RATED_BROWSEMENU_ALBUMS', 'RL_RATED_BROWSEMENU_GENRES', 'RL_RATED_BROWSEMENU_TRACKS'],
							offsets => [0, 1, 2, 3],
						};
					}
					if ($showratedtracksmenus >= 2) {
						push @groups, {
							library => 'RATINGSLIGHT_TOPRATED',
							translate => 1,
							names => ['PLUGIN_RATINGSLIGHT_MENUS_ARTISTMENU_TOPRATED', 'PLUGIN_RATINGSLIGHT_MENUS_ALBUMMENU_TOPRATED', 'PLUGIN_RATINGSLIGHT_MENUS_GENREMENU_TOPRATED', 'PLUGIN_RATINGSLIGHT_MENUS_TRACKSMENU_TOPRATED'],
							ids => ['RL_TOPRATED_BROWSEMENU_ARTISTS', 'RL_TOPRATED_BROWSEMENU_ALBUMS', 'RL_TOPRATED_BROWSEMENU_GENRES', 'RL_TOPRATED_BROWSEMENU_TRACKS'],
							offsets => [4, 5, 6, 7],
						};
					}
				}

				# exact rating menus. Libraries that are not registered are skipped below
				if ($showratedtracksmenus >= 4) {
					for (my $i = 10; $i <= 100; $i += 10) {
						my $ratingText = ($i/20).' '.($i == 20 ? string('PLUGIN_RATINGSLIGHT_STAR') : string('PLUGIN_RATINGSLIGHT_STARS')).' ';
						push @groups, {
							library => 'RATINGSLIGHT_EXACTRATING'.$i,
							translate => 0,
							names => [
								$ratingText.string('PLUGIN_RATINGSLIGHT_MENUS_ARTISTMENU_SUFFIX'),
								$ratingText.string('PLUGIN_RATINGSLIGHT_MENUS_ALBUMMENU_SUFFIX'),
								$ratingText.string('PLUGIN_RATINGSLIGHT_MENUS_GENREMENU_SUFFIX'),
								$ratingText.string('PLUGIN_RATINGSLIGHT_MENUS_TRACKSMENU_SUFFIX'),
							],
							ids => ['RL_EXACTRATING_BROWSEMENU_ARTISTS'.$i, 'RL_EXACTRATING_BROWSEMENU_ALBUMS'.$i, 'RL_EXACTRATING_BROWSEMENU_GENRES'.$i, 'RL_EXACTRATING_BROWSEMENU_TRACKS'.$i],
							offsets => [$i, $i, $i, $i],
						};
					}
				}
				# the source library is gone (LMS sends no event when a library is unregistered). Show nothing and sync the libraries
				my $sourceVLid = $prefs->get('browsemenus_sourceVL_id');
				if (defined($sourceVLid) && $sourceVLid ne '' && !Slim::Music::VirtualLibraries->getRealId($sourceVLid)) {
					initVLibsTimer();
					return $cb->({items => []});
				}

				my @items = ();
				foreach my $group (@groups) {
					my $library_id = Slim::Music::VirtualLibraries->getRealId($group->{library});
					next unless $library_id;
					foreach my $t (0 .. $#menuTypes) {
						my $menuType = $menuTypes[$t];
						next unless $prefs->get($menuType->{pref});
						push @items, {
							type => 'link',
							name => ($group->{translate} ? string($group->{names}->[$t]) : $group->{names}->[$t]).$browsemenus_sourceVL_name,
							icon => 'html/images/'.$menuType->{icon}.'.png',
							jiveIcon => 'html/images/'.$menuType->{icon}.'.png',
							id => $group->{ids}->[$t],
							condition => \&Slim::Menu::BrowseLibrary::isEnabledNode,
							weight => 209 + $group->{offsets}->[$t],
							cache => 1,
							url => $menuType->{feed},
							passthrough => [{library_id => $library_id, searchTags => ['library_id:'.$library_id]}],
						};
					}
				}
				$cb->({items => \@items});
			},
			weight => 88,
			cache => 0,
			icon => 'plugins/RatingsLight/html/images/rl_icon_svg.png',
			jiveIcon => 'plugins/RatingsLight/html/images/rl_icon_svg.png',
		});
		main::INFOLOG && $log->is_info && $log->info('Init of VL browse menus completed after '.(time() - $started).' seconds.');
	} else {
		main::INFOLOG && $log->is_info && $log->info('No VL browse menus for artists, albums, genres or tracks enabled in RL menu settings.');
	}
}

sub refreshVLtimer {
	main::DEBUGLOG && $log->is_debug && $log->debug('Killing existing timers for VL refresh to prevent multiple calls');
	Slim::Utils::Timers::killOneTimer(undef, \&syncVirtualLibraries);
	main::DEBUGLOG && $log->is_debug && $log->debug('Scheduling a delayed VL refresh');
	Slim::Utils::Timers::setTimer(undef, Time::HiRes::time() + 3, \&syncVirtualLibraries);
}


## IR remote rating

sub initIR {
	if ($prefs->get('enableIRremotebuttons')) {
		Slim::Control::Request::subscribe(\&newPlayerCheck, [['client']],[['new']]);
		Slim::Buttons::Common::addMode('PLUGIN.RatingsLight::Plugin', getFunctions(),\&Slim::Buttons::Input::Choice::setMode);
		main::DEBUGLOG && $log->is_debug && $log->debug('IR remote button rating enabled.');
	} else {
		Slim::Control::Request::unsubscribe(\&newPlayerCheck, [['client']],[['new']]);
	}
}

sub getFunctions {
	our %menuFunctions = (
		'saveremoteratings' => sub {
			my $rating100ScaleValue = undef;
			my ($client, $button, $digit) = @_;

			if (Slim::Music::Import->stillScanning) {
				main::DEBUGLOG && $log->is_debug && $log->debug('Access to rating values blocked until library scan is completed');
				$client->showBriefly({'line' => [string('PLUGIN_RATINGSLIGHT'),string('PLUGIN_RATINGSLIGHT_BLOCKED')]}, 3);
				return;
			}
			return unless $digit >= '0' && $digit <= '9';

			my $curTrack = Slim::Player::Playlist::track($client);
			$rating100ScaleValue = $digit * 20 if ($digit >= 0 && $digit <=5);

			if ($digit >= 6 && $digit <= 9) {
				my $currentRating = getRatingFromDB($curTrack, 1) || 0;
				$rating100ScaleValue = $currentRating - 20 if $digit == 6;
				$rating100ScaleValue = $currentRating + 20 if $digit == 7;
				$rating100ScaleValue = $currentRating - 10 if $digit == 8;
				$rating100ScaleValue = $currentRating + 10 if $digit == 9;
				$rating100ScaleValue = adjustRating($rating100ScaleValue, 1);
			}
			main::DEBUGLOG && $log->is_debug && $log->debug('IR command: button = '.$button.' ## digit = '.$digit.' ## trackURL = '.$curTrack->url.' ## track ID = '.$curTrack->id.' ## rating = '.$rating100ScaleValue);
			VFD_deviceRating($client, undef, undef, $curTrack->id, $curTrack->url, $curTrack, $rating100ScaleValue);
		},
	);
	return \%menuFunctions;
}

sub newPlayerCheck {
	my ($request) = @_;
	my $client = $request->client();
	my $model = getClientModel($client);

	if ((defined $client) && ($request->{_requeststr} eq 'client,new')) {
		foreach my $button (0..9) {
			Slim::Utils::Timers::setTimer($client, Time::HiRes::time() + 2, \&mapKeyHold, $button, "modefunction_PLUGIN.RatingsLight::Plugin->saveremoteratings_$button");
		}
		if ($model eq 'boom') {
			Slim::Utils::Timers::setTimer($client, Time::HiRes::time() + 2, \&mapKeyHold, 'arrow_down', "modefunction_PLUGIN.RatingsLight::Plugin->saveremoteratings_6");
			Slim::Utils::Timers::setTimer($client, Time::HiRes::time() + 2, \&mapKeyHold, 'arrow_up', "modefunction_PLUGIN.RatingsLight::Plugin->saveremoteratings_7");
		}
	}
}

sub mapKeyHold {
	# based on the func from Peter Watkins' plugin AllQuiet
	my ($client, $baseKeyName, $function) = @_;
	my $logless = $prefs->get('irmappinglogless');
	if (defined($client)) {
		my $mapsAltered = 0;
		my @maps = @{$client->irmaps};
		for (my $i = 0; $i < scalar(@maps) ; ++$i) {
			if (ref($maps[$i]) eq 'HASH') {
				my %mHash = %{$maps[$i]};
				foreach my $key (keys %mHash) {
					if (ref($mHash{$key}) eq 'HASH') {
						my %mHash2 = %{$mHash{$key}};
						# if no $baseKeyName.hold
						if ((!defined($mHash2{$baseKeyName.'.hold'})) || ($mHash2{$baseKeyName.'.hold'} eq 'dead')) {
							main::DEBUGLOG && $log->is_debug && $log->debug("Mapping $function to ${baseKeyName}.hold for $i-$key") unless $logless;
							if ((defined($mHash2{$baseKeyName}) || (defined($mHash2{$baseKeyName.'.*'}))) && (!defined($mHash2{$baseKeyName.'.single'}))) {
								$mHash2{$baseKeyName.'.single'} = $mHash2{$baseKeyName};
							}
							$mHash2{$baseKeyName.'.hold'} = $function;
							$mHash2{$baseKeyName.'.repeat'} = 'dead';
							$mHash2{$baseKeyName.'.hold_release'} = 'dead';
							# delete unqualified baseKeyName
							$mHash2{$baseKeyName} = undef;
							# delete baseKeyName.*
							$mHash2{$baseKeyName.'.*'} = undef;
							++$mapsAltered;
						} else {
							main::DEBUGLOG && $log->is_debug && $log->debug("${baseKeyName}.hold mapping already exists for $i-$key") unless $logless;
						}
						$mHash{$key} = \%mHash2;
					}
				}
				$maps[$i] = \%mHash;
			}
		}
		if ($mapsAltered > 0) {
			main::DEBUGLOG && $log->is_debug && $log->debug("Mapping ${baseKeyName}.hold to $function for \"'.$client->name().'\" in $mapsAltered modes") unless $logless;
			$client->irmaps(\@maps);
		}
	}
}


## rating log, playlist

sub addToRecentlyRatedPlaylist {
	my @newTracks = @_;
	my $playlistname = 'Recently Rated Tracks (Ratings Light)';
	my $recentlymaxcount = $prefs->get('recentlymaxcount');

	my $playlist = Slim::Schema->search('Playlist', {'title' => $playlistname })->first();
	if (!$playlist) {
		Slim::Control::Request::executeRequest(undef, ['playlists', 'new', 'name:'.$playlistname]);
		$playlist = Slim::Schema->search('Playlist', {'title' => $playlistname })->first();
	}
	return unless $playlist;

	my @PLtracks = $playlist->tracks;
	my %trackIDsInPL = map {$_->id => 1} @PLtracks;
	my $addedCount = 0;

	foreach my $track (@newTracks) {
		if ($trackIDsInPL{$track->id}) {
			main::DEBUGLOG && $log->is_debug && $log->debug('Track "'.$track->title.'" is already in "Recently Rated Tracks" playlist. Won\'t add duplicate.');
			next;
		}
		push @PLtracks, $track;
		$trackIDsInPL{$track->id} = 1;
		$addedCount++;
	}
	return unless $addedCount;

	# keep only the newest tracks
	if ((scalar @PLtracks > 1) && (scalar @PLtracks > $recentlymaxcount)) {
		my $deleteTrackCount = scalar @PLtracks - $recentlymaxcount;
		main::DEBUGLOG && $log->is_debug && $log->debug("Max. allowed playlist track count = $recentlymaxcount. Will remove $deleteTrackCount track(s) from the start of the playlist.");
		splice(@PLtracks, 0, $deleteTrackCount);
	}

	$playlist->setTracks(\@PLtracks);
	$playlist->update;
	main::idleStreams();
	Slim::Player::Playlist::scheduleWriteOfPlaylist(undef, $playlist);
	main::DEBUGLOG && $log->is_debug && $log->debug('Added '.$addedCount.($addedCount == 1 ? ' track' : ' tracks').' to "Recently Rated Tracks" playlist');
}

sub logRatedTrack {
	my ($track, $rating100ScaleValue, $previousRating100ScaleValue) = @_;
	my $ratingtimestamp = strftime "%Y-%m-%d -- %H:%M:%S", localtime time;
	my $logFileName = 'RL_Rating-Log.txt';
	my $logDir = $prefs->get('rlfolderpath');

	# log rotation
	my $fullfilepath = catfile($logDir, $logFileName);
	if (-f $fullfilepath) {
		my $logfilesize = stat($fullfilepath)->size;
		if ($logfilesize > 102400) {
			my $filename_oldlogfile = 'RL_Rating-Log.1.txt';
			my $fullpath_oldlogfile = catfile($logDir, $filename_oldlogfile);
				if (-f $fullpath_oldlogfile) {
					unlink $fullpath_oldlogfile;
				}
			move($fullfilepath, $fullpath_oldlogfile) or $log->error("Could not rotate log file: $!");
		}
	}

	# write log info to file
	my $filename = catfile($logDir, $logFileName);
	my $output = FileHandle->new($filename, '>>:utf8') or do {
		$log->error('Could not open '.$filename.' for writing. Does the RatingsLight folder exist? Does LMS have read/write permissions (755) for the (parent) folder?');
		return;
	};
	print $output $ratingtimestamp."\n";

	my $trackDetails = '';
	$trackDetails .= "Title:\t ".$track->title."\n" if $track->title;
	$trackDetails .= "Artist:\t ".$track->artist->name."\n" if $track->artist;
	$trackDetails .= "Album Artist:\t ".$track->album->contributor->name."\n" if $track->album->contributor;
	$trackDetails .= "Album:\t ".$track->album->title."\n" if $track->album;
	print $output $trackDetails;
	print $output 'Previous Rating: '.($previousRating100ScaleValue/20).' ('.$previousRating100ScaleValue.') --> New Rating: '.($rating100ScaleValue/20).' ('.$rating100ScaleValue.")\n\n";
	close $output;
}

sub writeUnmatchedTracksToFile {
	my $filename = catfile($prefs->get('rlfolderpath'), 'RL_Restore-Unmatched-Tracks.txt');
	my $output = FileHandle->new($filename, '>:utf8') or do {
		$log->error('Could not open '.$filename.' for writing. Does the RatingsLight folder exist? Does LMS have read/write permissions (755) for the (parent) folder?');
		return;
	};
	print $output strftime("%Y-%m-%d -- %H:%M:%S", localtime time)."\n";
	print $output scalar(@unmatchedTrackURLs)." track(s) could not be matched during the last restore:\n\n";
	print $output $_."\n" foreach @unmatchedTrackURLs;
	close $output;
}

sub clearAllRatings {
	my $dontRefresh = shift;
	if (Slim::Music::Import->stillScanning) {
		main::DEBUGLOG && $log->is_debug && $log->debug('Access to rating values blocked until library scan is completed');
		return;
	}

	if ($prefs->get('status_clearingallratings') == 1) {
		$log->warn('Clearing ratings is already in progress, please wait for the previous action to finish');
		return;
	}
	$prefs->set('status_clearingallratings', 1);
	my $started = time();

	my $dbh = Slim::Schema->dbh;
	eval {
		$dbh->do("update tracks_persistent set rating = null, lastRated = null, prevRating = null where tracks_persistent.rating is not null or prevRating is not null");
	};
	if ($@) {
		$log->error("Database error: $@");
	}

	main::DEBUGLOG && $log->is_debug && $log->debug('Clearing all ratings completed after '.(time() - $started).' seconds.');
	$prefs->set('status_clearingallratings', 0);

	refreshAll() unless $dontRefresh;
}


## set/get rating

sub writeRatingToDB {
	my ($trackID, $trackURL, $trackURLmd5, $track, $rating100ScaleValue, $dontlogthis, $deferredPlaylistTracks) = @_;
	main::DEBUGLOG && $log->is_debug && $log->debug("trackID = ".Data::Dump::dump($trackID)."\ntrackURL = ".Data::Dump::dump($trackURL)."\ntrackURLmd5 = ".Data::Dump::dump($trackURLmd5)."\ntrack obj = ".($track ? 1 : 0)."\nrating = ".Data::Dump::dump($rating100ScaleValue)."\ndontlogthis = ".Data::Dump::dump($dontlogthis));

	if (defined($rating100ScaleValue) && (($rating100ScaleValue < 0) || ($rating100ScaleValue > 100))) {
		$rating100ScaleValue = adjustRating($rating100ScaleValue, 1);
	}

	# use trackID, trackURLmd5 or trackURL to find track obj
	if (!$track && defined($trackID)) {
		$track = Slim::Schema->rs('Track')->find($trackID);
		main::DEBUGLOG && $log->is_debug && $log->debug('Found track obj using trackID');
	}
	if (!$track && defined($trackURLmd5)) {
		$track = Slim::Schema->rs('Track')->single({'urlmd5' => $trackURLmd5});
		main::DEBUGLOG && $log->is_debug && $log->debug('Found track obj using trackURLmd5');
	}
	if (!$track && defined($trackURL)) {
		$track = Slim::Schema->rs('Track')->objectForUrl($trackURL);
		main::DEBUGLOG && $log->is_debug && $log->debug('Found track obj using trackURL');
	}

	if (!$track || !blessed($track) || !(UNIVERSAL::isa($track, 'Slim::Schema::Track') || UNIVERSAL::isa($track, 'Slim::Schema::RemoteTrack'))) {
		$log->error("Couldn't find blessed track (local or remote). Rating failed. trackID: ".Data::Dump::dump($trackID)." ## trackURL: ".Data::Dump::dump($trackURL)." ## trackURLmd5: ".Data::Dump::dump($trackURLmd5));
		return 0;
	}

	main::DEBUGLOG && $log->is_debug && $log->debug("Trying to set rating ".($rating100ScaleValue // 'NULL')." for: ".$track->url);
	my $previousRating100ScaleValue = getRatingFromDB($track, 1);
	if (defined($rating100ScaleValue) && ($rating100ScaleValue == $previousRating100ScaleValue)) {
		main::DEBUGLOG && $log->is_debug && $log->debug('Skipping database write - track rating not updated: requested value matches existing.');
		return 1;
	}

	my $dbh = Slim::Schema->dbh;
	my $rowsAffected = 0;
	eval {
		$rowsAffected = $dbh->do('update tracks_persistent set rating = ?, lastRated = ?, prevRating = ? where urlmd5 = ?', undef, $rating100ScaleValue, int(time()), $previousRating100ScaleValue, $track->urlmd5);
		if (!$rowsAffected || $rowsAffected == 0) {
			$rowsAffected = $dbh->do('update tracks_persistent set rating = ?, lastRated = ?, prevRating = ? where url = ?', undef, $rating100ScaleValue, int(time()), $previousRating100ScaleValue, $track->url);
		}
		if (!$rowsAffected || $rowsAffected == 0) {
			$log->warn("No tracks_persistent row for urlmd5 '".$track->urlmd5."' (track: '".$track->url."') - rating not saved. This can happen when another track in the library shares the same MusicBrainz ID tag.");
		}
	};
	if ($@) {
		$log->warn("Database error while writing rating for track '".$track->url."': $@");
		return 0;
	}

	# confirm and log new rating value
	unless ($dontlogthis) {
		my $newTrackRating = getRatingFromDB($track, 1);
		if (defined($newTrackRating) && $newTrackRating == $rating100ScaleValue) {
			main::DEBUGLOG && $log->is_debug && $log->debug('Rating successful. Track title: '.$track->title.' ## New rating = '.($rating100ScaleValue/20).' ('.$rating100ScaleValue.')');
			logRatedTrack($track, $rating100ScaleValue, $previousRating100ScaleValue) if $prefs->get('uselogfile');
			if ($prefs->get('userecentlyratedplaylist')) {
				if ($deferredPlaylistTracks) {
					push @{$deferredPlaylistTracks}, $track;
				} else {
					addToRecentlyRatedPlaylist($track);
				}
			}
		} else {
			$log->warn("Couldn't confirm that the track was successfully rated. Won't add track to rating log file or recently rated playlist. Track: ".$track->url);
		}
	}
	return 1;
}

sub getRatingFromDB {
	my ($track, $raw) = @_;
	my $rating100ScaleValue = 0;

	if ($track && !blessed($track)) {
		main::DEBUGLOG && $log->is_debug && $log->debug('Track is not blessed');
		$track = Slim::Schema->find('Track', $track->{id});
		if (!blessed($track)) {
			main::INFOLOG && $log->is_info && $log->info('No blessed track object found');
			return $rating100ScaleValue;
		}
	}

	# check for dead/moved/non-library local tracks
	main::DEBUGLOG && $log->is_debug && $log->debug('Track "'.$track->title.'" is remote but has no extid, probably not part of LMS library.') if ((Slim::Music::Info::isRemoteURL($track->url) == 1) && (!defined($track->extid)) && $track->url !~ m|^dynamicplaylist://(.*)$|);
	if ((Slim::Music::Info::isRemoteURL($track->url) != 1) && (!defined($track->filesize))) {
		main::INFOLOG && $log->is_info && $log->info('Local track with zero filesize in db - track dead or moved??? Track URL: '.$track->url);
		return $rating100ScaleValue;
	}

	# use sqlite instead of LMS method in case library has tracks with identical MusicBrainz IDs
	main::DEBUGLOG && $log->is_debug && $log->debug('Trying to get rating with sqlite and url: '.$track->url) if $debugVerbose;
	my $trackURL = $track->url;
	my $foundRating;
	my $dbh = Slim::Schema->dbh;
	eval {
		my $sth = $dbh->prepare('select rating from tracks_persistent where urlmd5 = ?');
		$sth->execute($track->urlmd5);
		$sth->bind_columns(undef, \$foundRating);
		$sth->fetch();
		$sth->finish();
		if (!defined $foundRating) {
			$sth = $dbh->prepare('select rating from tracks_persistent where url = ?');
			$sth->execute($trackURL);
			$sth->bind_columns(undef, \$foundRating);
			$sth->fetch();
			$sth->finish();
		}
	};
	if ($@) { main::DEBUGLOG && $log->is_debug && $log->debug("error: $@"); }
	$rating100ScaleValue = $foundRating || 0;

	main::DEBUGLOG && $log->is_debug && $log->debug("Found rating $rating100ScaleValue for url: ".$track->url) if $debugVerbose;
	return $raw ? $rating100ScaleValue : adjustRating($rating100ScaleValue);
}

sub getRating {
	my $request = shift;
	main::DEBUGLOG && $log->is_debug && $log->debug('request params = '.Data::Dump::dump($request->getParamsCopy()));

	my $scanning = Slim::Music::Import->stillScanning;

	if ($request->isNotQuery([['ratingslight'],['getrating']])) {
		$log->error('incorrect command');
		$request->setStatusBadDispatch();
		return;
	}

	my $trackID = $request->getParam('_trackid');
	if (defined($trackID) && $trackID =~ /^track_id:(.*)$/) {
		$trackID = $1;
	} elsif (!defined($trackID)) {
		$request->setStatusBadDispatch();
		$log->error("Can't get rating. No (valid) track ID found. Provided track ID was ".Data::Dump::dump($trackID));
		return;
	}

	my $track = Slim::Schema->find('Track', $trackID);
	if (!$track) {
		if ($scanning) {
			$request->addResult('scanning', 1);
			$request->setStatusDone();
			return;
		}
		$log->error("Can't get rating. Track not found for ID: $trackID");
		$request->setStatusBadParams();
		return;
	}

	my $rawRating = getRatingFromDB($track, 1);
	my $rating100ScaleValue = adjustRating($rawRating);

	$request->addResult('scanning', 1) if $scanning;
	$request->addResult('rating', $rating100ScaleValue/20);
	$request->addResult('ratingpercentage', $rating100ScaleValue);
	$request->addResult('rawratingpercentage', $rawRating) if $rawRating != $rating100ScaleValue;

	# rating history is optional, omit missing values
	my ($lastRated, $prevRating);
	eval {
		my $dbh = Slim::Schema->dbh;
		my $sth = $dbh->prepare('select lastRated, prevRating from tracks_persistent where urlmd5 = ?');
		$sth->execute($track->urlmd5);
		$sth->bind_columns(undef, \$lastRated, \$prevRating);
		my $found = $sth->fetch();
		$sth->finish();
		if (!$found) {
			$sth = $dbh->prepare('select lastRated, prevRating from tracks_persistent where url = ?');
			$sth->execute($track->url);
			$sth->bind_columns(undef, \$lastRated, \$prevRating);
			$sth->fetch();
			$sth->finish();
		}
	};
	if ($@) {
		$log->warn("Database error while retrieving rating history: $@");
	}
	if (defined($lastRated) && $lastRated =~ /^\d+(\.\d+)?\z/) {
		$request->addResult('lastrated', $lastRated + 0);
	}
	if (defined($prevRating) && $prevRating =~ /^\d+(\.\d+)?\z/) {
		my $prevRatingAdjusted = adjustRating($prevRating);
		$request->addResult('previousrating', $prevRatingAdjusted/20);
		$request->addResult('previousratingpercentage', $prevRatingAdjusted);
	}
	$request->setStatusDone();
}

sub getRatingTextLine {
	my ($rating100ScaleValue, $appended) = @_;
	my $nobreakspace = HTML::Entities::decode_entities('&#xa0;'); # "NO-BREAK SPACE" - HTML Entity (hex): &#xa0;
	my $displayratingchar = $prefs->get('displayratingchar'); # 0 = common text star *, 1 = "blackstar" - HTML Entity (hex): &#x2605
	my $ratingchar = $displayratingchar ? HTML::Entities::decode_entities('&#x2605;') : ' *';
	my $fractionchar = HTML::Entities::decode_entities('&#xbd;'); # "vulgar fraction one half" - HTML Entity (hex): &#xbd;
	my $text = string('PLUGIN_RATINGSLIGHT_LANGSTRING_UNRATED');

	if ($rating100ScaleValue > 0) {
		$rating100ScaleValue = adjustRating($rating100ScaleValue);
		my $detecthalfstars = ($rating100ScaleValue % 20 == 10) ? 1 : 0;
		my $ratingstars = int($rating100ScaleValue / 20);

		if ($detecthalfstars == 1) {
			if ($displayratingchar) {
				$text = ($ratingchar x $ratingstars).$fractionchar;
			} else {
				$text = ($ratingchar x $ratingstars).' '.$fractionchar;
			}
		} else {
			$text = ($ratingchar x $ratingstars);
		}

		if ($appended) {
			if ($displayratingchar) {
				my $sepchar = HTML::Entities::decode_entities('&#x2022;'); # "bullet" - HTML Entity (hex): &#x2022;
				$text = $nobreakspace.$sepchar.$nobreakspace.$text;
			} else {
				$text = $nobreakspace.'('.$text.$nobreakspace.')';
			}
		}
	}
	return $text;
}

sub adjustRating {
	my ($rating100ScaleValue, $sanityCheckOnly) = @_;
	return 0 if ((!defined $rating100ScaleValue) || ($rating100ScaleValue < 0));
	return 100 if $rating100ScaleValue > 100;
	$rating100ScaleValue = int(($rating100ScaleValue + 5)/10) * 10 unless $sanityCheckOnly;
	return $rating100ScaleValue;
}

sub ratingValidator {
	my ($rating, $ratingScale) = @_;
	main::DEBUGLOG && $log->is_debug && $log->debug('rating = '.$rating.' -- ratingScale = '.Data::Dump::dump($ratingScale));
	$rating =~ s/\s+//g; # remove all whitespace characters

	if ($ratingScale && $ratingScale eq 'percent' && (($rating !~ /^\d+\z/) || ($rating < 0 || $rating > 100))) {
		$log->error("Can't set rating. Invalid rating value! Rating values for 'setratingpercent' have to be on a scale from 0 to 100. The provided rating value was ".Data::Dump::dump($rating));
		return undef;
	}

	if (!defined($ratingScale) && (($rating !~ /^\d+(\.5)?\z/) || ($rating < 0 || $rating > 5))) {
		$log->error("Can't set rating. Invalid rating value! Rating values for 'setrating' have to be on a scale from 0 to 5. The provided rating value was ".Data::Dump::dump($rating));
		return undef;
	}
	return $rating;
}


## title formats

sub getTitleFormat_Rating {
	my $track = shift;
	my $appended = shift;
	my $ratingtext = HTML::Entities::decode_entities('&#xa0;'); # "NO-BREAK SPACE" - HTML Entity (hex): &#xa0;

	# get local track if unblessed
	if ($track && !blessed($track)) {
		main::DEBUGLOG && $log->is_debug && $log->debug('Track is not blessed');
		my $trackObj = Slim::Schema->find('Track', $track->{id});
		if (blessed($trackObj)) {
			$track = $trackObj;
		} else {
			my $trackURL = $track->{'url'};
			main::DEBUGLOG && $log->is_debug && $log->debug('Slim::Schema->find found no blessed track object for id. Trying to retrieve track object with url: '.Data::Dump::dump($trackURL));
			if (defined ($trackURL)) {
				if (Slim::Music::Info::isRemoteURL($trackURL) == 1) {
					$track = Slim::Schema->can('libraryObjectForUrl') ? Slim::Schema->libraryObjectForUrl($trackURL) : Slim::Schema->_retrieveTrack($trackURL);
					main::DEBUGLOG && $log->is_debug && $log->debug('Track is remote. Retrieved trackObj = '.Data::Dump::dump($track));
				} else {
					$track = Slim::Schema->rs('Track')->single({'url' => $trackURL});
					main::DEBUGLOG && $log->is_debug && $log->debug('Track is not remote. TrackObj for url = '.Data::Dump::dump($track));
				}
			} else {
				return '';
			}
		}
	}

	if ($track) {
		my $rating100ScaleValue = getRatingFromDB($track, 0);
		if ($rating100ScaleValue > 4) {
			$ratingtext = getRatingTextLine($rating100ScaleValue, $appended ? 'appended' : () );
		}
	}
	return $ratingtext;
}

sub getTitleFormat_Rating_AppendedStars {
	my $track = shift;
	my $ratingtext = getTitleFormat_Rating($track, 'appended');
	return $ratingtext;
}

sub addTitleFormat {
	my $titleformat = shift;
	my $titleFormats = $serverPrefs->get('titleFormat');
	foreach my $format (@{$titleFormats}) {
		if ($titleformat eq $format) {
			return;
		}
	}
	push @{$titleFormats},$titleformat;
	$serverPrefs->set('titleFormat',$titleFormats);
}

sub refreshTitleFormats {
	for my $client (Slim::Player::Client::clients()) {
		next unless $client && $client->controller();
		main::DEBUGLOG && $log->is_debug && $log->debug("Refreshing title formats on client '".$client->name."'");
		$client->currentPlaylistUpdateTime(Time::HiRes::time());
	}
}



## misc

sub updatePersistentTable {
	if (Slim::Music::Import->stillScanning) {
		main::DEBUGLOG && $log->is_debug && $log->debug("Can't update tracks_persistent table until library scan is completed");
		setUpdatePersistentTableTimer();
		return;
	}
	my $started = time();
	my $dbh = Slim::Schema->dbh;
	my $sth = $dbh->table_info();
	my $tableExists;
	eval {
		while (my ($qual, $owner, $table, $type) = $sth->fetchrow_array()) {
			if ($table eq 'tracks_persistent') {
				$tableExists = 1;
			}
		}
	};
	if ($@) {
		$log->error("Database error: $@");
	}
	$sth->finish();
	main::DEBUGLOG && $log->is_debug && $log->debug('No tracks_persistent table found.') if !$tableExists;

	# check for new columns
	if ($tableExists) {
		my %colNames = ();
		eval {
			my $colSth = $dbh->prepare(q{pragma table_info(tracks_persistent)});
			$colSth->execute();
			my $colName;
			$colSth->bind_col(2, \$colName);
			while ($colSth->fetch()) {
				$colNames{$colName} = 1 if $colName;
			}
			$colSth->finish();
		};
		if ($@) {
			$log->error("Database error reading table info: $@");
		}

		if ($colNames{'lastRated'} && $colNames{'prevRating'}) {
			main::DEBUGLOG && $log->is_debug && $log->debug('tracks_persistent table columns "lastRated" and "prevRating" already exist. No DB update required.');
		} else {
			main::DEBUGLOG && $log->is_debug && $log->debug('Creating tracks_persistent table columns "lastRated" and "prevRating"');
			eval {
				$dbh->do('alter table tracks_persistent add column lastRated INTEGER');
			};
			if ($@) {
				$log->error("Database error adding column lastRated: $@");
			}
			eval {
				$dbh->do('alter table tracks_persistent add column prevRating INTEGER');
			};
			if ($@) {
				$log->error("Database error adding column prevRating: $@");
			}

			# create indices
			main::DEBUGLOG && $log->is_debug && $log->debug('Creating indices for new columns');
			eval {
				$dbh->do('create index if not exists persistentdb.trackLastRatedIndex ON tracks_persistent (lastRated)');
			};
			if ($@) {
				$log->error("Database error creating index trackLastRatedIndex: $@");
			}
			eval {
				$dbh->do('create index if not exists persistentdb.trackPrevRatingIndex ON tracks_persistent (prevRating)');
			};
			if ($@) {
				$log->error("Database error creating index trackPrevRatingIndex: $@");
			}
			main::DEBUGLOG && $log->is_debug && $log->debug('DB update completed after '.(time() - $started).' seconds.');
		}
	}
}

sub refreshAll {
	Slim::Music::Info::clearFormatDisplayCache();
	refreshTitleFormats();
	refreshVLtimer();
}

sub _isNonTrackRow {
	my $track = shift;
	my $contentType = blessed($track) ? $track->content_type : undef;
	return 0 unless $contentType && $nonTrackContentTypes{$contentType};
	main::DEBUGLOG && $log->is_debug && $log->debug('Ignoring non-track row. Content type: '.$contentType.' ## URL: '.($track->url // 'n/a'));
	return 1;
}

sub quickCountSQL {
	my ($sqlstatement, @bindParams) = @_;
	my $dbh = Slim::Schema->dbh;
	my $trackCount = 0;
	eval {
		my $sth = $dbh->prepare($sqlstatement);
		$sth->execute(@bindParams);
		$trackCount = $sth->fetchrow || 0;
		$sth->finish();
	};
	if ($@) {
		$log->error("Database error in quickCountSQL: $@");
	}
	main::DEBUGLOG && $log->is_debug && $log->debug('Track count = '.$trackCount);
	return $trackCount;
}

sub createRLfolder {
	my $rlParentFolderPath = $prefs->get('rlparentfolderpath') || Slim::Utils::OSDetect::dirsFor('prefs');
	my $rlFolderPath = catdir($rlParentFolderPath, 'RatingsLight');
	eval {
		mkdir($rlFolderPath, 0755) unless (-d $rlFolderPath);
	} or do {
		$log->error("Could not create RatingsLight folder in parent folder '$rlParentFolderPath'! Please make sure that LMS has read/write permissions (755) for the parent folder.");
		return;
	};
	$prefs->set('rlfolderpath', $rlFolderPath);
}

sub trimStringLength {
	my ($thisString, $maxlength) = @_;
	if (defined $thisString && (length($thisString) > $maxlength)) {
		$thisString = substr($thisString, 0, $maxlength).'...';
	}
	return $thisString;
}

sub getClientModel {
	my $client = shift;
	return '' unless defined $client;
	return $client->model;
}

sub padnum {
	use integer;
	sprintf("%02d", $_[0]);
}

1;
