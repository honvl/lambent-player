import 'dart:async';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter/services.dart';
import 'package:get_it/get_it.dart';
import 'package:server_core/server_core.dart';

import '../../preference/preference_constants.dart';
import '../../preference/user_preferences.dart';
import '../../util/overview_text.dart';
import '../../util/platform_detection.dart';
import '../../util/playback_time_label.dart';
import '../models/aggregated_item.dart';
import '../models/bookshelf_detail.dart';
import '../models/home_row.dart';
import '../utils/latest_media_row_normalizer.dart';
import 'deep_link_service.dart';

/// Bridges the Apple TV Top Shelf extension: writes a cached snapshot of the
/// "Latest" home content into the shared App Group container (consumed by the
/// MoonfinTopShelf extension) and routes the `moonfin://` deep links the shelf
/// emits back into the app.
///
/// tvOS draws none of a title's text on the shelf, so the native side draws
/// what [cardText] says onto each title's picture (TopShelfCard.swift).
///
/// With no cache file the extension returns nothing and tvOS shows the static
/// Top Shelf image from the brand assets instead, which is what the banner
/// setting and signing out both rely on.
class TopShelfService {
  // One instance app wide, so signing out or switching the setting can cancel
  // a write the home screen already scheduled and reuse the rows it was given.
  factory TopShelfService() => _instance;
  TopShelfService._();
  static final TopShelfService _instance = TopShelfService._();

  static const _channel = MethodChannel('moonfin/appletv_topshelf');
  static const _maxItems = 15;
  static const _debounceDelay = Duration(seconds: 2);

  static const _image1xMaxWidth = 1920;
  static const _image1xMaxHeight = 1080;
  static const _image2xMaxWidth = 3840;
  static const _image2xMaxHeight = 2160;
  static const _logoMaxWidth = 1240;

  /// What a card says that the home rows don't bring: genres and the file's
  /// picture and sound.
  static const _detailFields = 'Overview,Genres,MediaSources,MediaStreams';
  static const _detailTimeout = Duration(seconds: 20);

  Timer? _debounce;
  List<HomeRow>? _lastRows;

  /// The full records of the titles now on the shelf, by [_key], so a home
  /// that reloads with the same titles asks the server for nothing.
  Map<String, AggregatedItem> _details = {};

  /// Counts the writes and clears, so one that was waiting on the server knows
  /// that a later one took its place.
  int _turn = 0;

  /// Schedules a Top Shelf cache refresh, coalescing the rapid successive
  /// calls a single home load produces into one write.
  void update(List<HomeRow> rows) {
    if (!PlatformDetection.isAppleTV) return;
    _lastRows = rows;
    _debounce?.cancel();
    _debounce = Timer(_debounceDelay, () => unawaited(_writeCache(rows)));
  }

  /// Rewrites the shelf from the rows it last saw, for when the setting
  /// changes while the home is already loaded. Does nothing before the first
  /// home load, which writes the shelf on its own.
  void refresh() {
    if (!PlatformDetection.isAppleTV) return;
    final rows = _lastRows;
    if (rows == null) return;
    _debounce?.cancel();
    unawaited(_writeCache(rows));
  }

  /// Drops the cached snapshot so the shelf falls back to the Moonfin banner.
  /// Called on sign out, so the last account's artwork doesn't stay on the
  /// Apple TV home screen for whoever picks up the remote next.
  void clear() {
    if (!PlatformDetection.isAppleTV) return;
    _debounce?.cancel();
    _lastRows = null;
    _details = {};
    _turn++;
    unawaited(_channel.invokeMethod('clearCache').catchError((_) {}));
  }

  void dispose() {
    _debounce?.cancel();
    _debounce = null;
    _lastRows = null;
  }

  /// Only the Latest rows feed the shelf. Favorites, Last Played, Since You
  /// Watched and Rewatch share [HomeRowType.latestMedia], so the type alone
  /// would put whichever of them sits highest on the home up there.
  @visibleForTesting
  static bool isLatestRow(HomeRow row) =>
      row.rowType == HomeRowType.latestMedia &&
      (row.id.startsWith('latest_') ||
          row.id.startsWith('${mergedTypeRowIdPrefix}latest_'));

  Future<void> _writeCache(List<HomeRow> rows) async {
    final turn = ++_turn;
    try {
      final content = GetIt.instance<UserPreferences>().get(
        UserPreferences.topShelfContent,
      );
      if (content == TopShelfContent.appBanner) {
        await _channel.invokeMethod('clearCache');
        return;
      }

      final latest = rows
          .where(isLatestRow)
          .expand((row) => row.items)
          .where((item) => item.id.isNotEmpty)
          .take(_maxItems)
          .toList();
      final client = GetIt.instance<MediaServerClient>();
      await _loadDetails(latest, client);
      if (turn != _turn) return;

      final items = [
        for (final item in latest)
          itemPayload(item, client.imageApi, details: _details[_key(item)]),
      ];

      if (items.isEmpty) {
        await _channel.invokeMethod('clearCache');
        return;
      }

      await _channel.invokeMethod('writeCache', {
        'sections': [
          {
            'id': 'latest',
            'title': 'Latest',
            'items': items,
            'landscape': true,
          },
        ],
      });
    } catch (_) {}
  }

  static String _key(AggregatedItem item) => '${item.serverId}/${item.id}';

  /// Fills [_details] for [items], asking for the ones it lacks in one
  /// request. A title the server doesn't answer for goes by its row's record.
  Future<void> _loadDetails(
    List<AggregatedItem> items,
    MediaServerClient client,
  ) async {
    final known = {
      for (final item in items) _key(item): ?_details[_key(item)],
    };
    final missing = {
      for (final item in items)
        if (!known.containsKey(_key(item))) item.id: item,
    };
    if (missing.isNotEmpty) {
      try {
        final response = await client.itemsApi
            .getItems(ids: missing.keys.toList(), fields: _detailFields)
            .timeout(_detailTimeout);
        for (final raw in response['Items'] as List? ?? const []) {
          if (raw is! Map) continue;
          final row = missing[raw['Id']?.toString()];
          if (row == null) continue;
          known[_key(row)] = AggregatedItem(
            id: row.id,
            serverId: row.serverId,
            rawData: {...row.rawData, ...raw.cast<String, dynamic>()},
          );
        }
      } catch (_) {}
    }
    _details = known;
  }

  /// What a title's card says. An episode goes under its show's name.
  @visibleForTesting
  static Map<String, dynamic> cardText(AggregatedItem item) {
    final isEpisode = item.type == 'Episode';
    final series = item.seriesName?.trim() ?? '';
    final underSeries = isEpisode && series.isNotEmpty;
    final season = item.parentIndexNumber;
    final number = item.indexNumber;
    final episode = [
      if (season != null && number != null) 'S$season E$number',
      if (item.name.isNotEmpty) item.name,
    ].join('  \u00B7  ');

    final runtime = item.runtime;
    final score = item.communityRating;
    final rating = item.officialRating?.trim() ?? '';
    final facts = [
      if (item.productionYear case final year?) '$year',
      if (runtime != null && runtime.inMinutes > 0) formatRuntimeShort(runtime),
      if (score != null && score > 0) '\u2605 ${score.toStringAsFixed(1)}',
      ...item.genres.take(2),
    ];

    final specs = BookshelfDetail.fromItem(item.id, item);
    // Lambent Server names Atmos in the track's label, not in a profile.
    final atmos =
        specs.atmos ||
        item.mediaStreams.any(
          (stream) =>
              stream['Type'] == 'Audio' &&
              '${stream['DisplayTitle']}'.toLowerCase().contains('atmos'),
        );
    final badges = [
      if (rating.isNotEmpty) rating,
      ?item.videoResolution,
      ?specs.hdr,
      if (atmos) 'Atmos',
    ];

    final summary = cleanOverview(item.overview).trim();
    return {
      'headline': underSeries ? series : item.name,
      if (underSeries && episode.isNotEmpty) 'episode': episode,
      'facts': facts,
      'badges': badges,
      if (summary.isNotEmpty) 'summary': summary,
    };
  }

  @visibleForTesting
  static Map<String, dynamic> itemPayload(
    AggregatedItem row,
    ImageApi imageApi, {
    AggregatedItem? details,
  }) {
    final item = details ?? row;
    final id = item.id;
    final serverId = item.serverId;
    final query = serverId.isEmpty
        ? 'id=$id'
        : 'id=$id&serverId=${Uri.encodeQueryComponent(serverId)}';

    String? image1x;
    String? image2x;

    final thumbTag = item.thumbImageTag;
    final backdropTags = item.backdropImageTags;
    final parentBackdropId = item.parentBackdropItemId;
    final parentBackdropTags = item.parentBackdropImageTags;
    final primaryTag = item.primaryImageTag;

    // A thumb often has the title on it already, or is an episode's small still.
    if (backdropTags.isNotEmpty) {
      image1x = imageApi.getBackdropImageUrl(
        id,
        maxWidth: _image1xMaxWidth,
        tag: backdropTags.first,
      );

      image2x = imageApi.getBackdropImageUrl(
        id,
        maxWidth: _image2xMaxWidth,
        tag: backdropTags.first,
      );
    } else if (item.type != 'Video' &&
        item.type != 'MusicVideo' &&
        parentBackdropId != null &&
        parentBackdropTags.isNotEmpty) {
      // Episodes carry no backdrop of their own and borrow the series one.
      image1x = imageApi.getBackdropImageUrl(
        parentBackdropId,
        maxWidth: _image1xMaxWidth,
        tag: parentBackdropTags.first,
      );

      image2x = imageApi.getBackdropImageUrl(
        parentBackdropId,
        maxWidth: _image2xMaxWidth,
        tag: parentBackdropTags.first,
      );
    } else if (thumbTag != null && thumbTag.isNotEmpty) {
      image1x = imageApi.getThumbImageUrl(
        id,
        maxWidth: _image1xMaxWidth,
        tag: thumbTag,
      );

      image2x = imageApi.getThumbImageUrl(
        id,
        maxWidth: _image2xMaxWidth,
        tag: thumbTag,
      );
    } else if (primaryTag != null && primaryTag.isNotEmpty) {
      image1x = imageApi.getPrimaryImageUrl(
        id,
        maxHeight: _image1xMaxHeight,
        tag: primaryTag,
      );

      image2x = imageApi.getPrimaryImageUrl(
        id,
        maxHeight: _image2xMaxHeight,
        tag: primaryTag,
      );
    }

    final logoTag = item.logoImageTag;
    final parentLogoTag = item.seriesLogoImageTag;
    final parentLogoId =
        item.rawData['ParentLogoItemId']?.toString() ?? item.seriesId;
    final logo = logoTag != null && logoTag.isNotEmpty
        ? imageApi.getLogoImageUrl(id, maxWidth: _logoMaxWidth, tag: logoTag)
        : parentLogoTag != null &&
              parentLogoTag.isNotEmpty &&
              parentLogoId != null
        ? imageApi.getLogoImageUrl(
            parentLogoId,
            maxWidth: _logoMaxWidth,
            tag: parentLogoTag,
          )
        : null;

    return {
      ...cardText(item),
      'id': id,
      'title': item.displayTitle,
      'logoURL': ?logo,
      'imageURL': ?image1x,
      'contentImageURL': ?image1x,
      'imageURL2x': ?image2x,
      'displayURL': 'moonfin://item?$query',
      'playURL': 'moonfin://play?$query',
    };
  }

  /// Starts listening for Top Shelf deep links (and drains any link the app
  /// was cold-launched with), forwarding resolved route paths to [onRoute].
  void startDeepLinkListener(void Function(String route) onRoute) {
    if (!PlatformDetection.isAppleTV) return;

    void dispatch(String? url) {
      if (url == null) return;
      final uri = Uri.tryParse(url);
      if (uri == null) return;
      final route = DeepLinkService.routeForDeepLink(uri);
      if (route != null) onRoute(route);
    }

    _channel.setMethodCallHandler((call) async {
      if (call.method == 'onDeepLink') {
        dispatch(call.arguments as String?);
      }
      return null;
    });

    () async {
      try {
        dispatch(await _channel.invokeMethod<String>('getInitialDeepLink'));
      } catch (_) {}
    }();
  }
}
