import 'package:flutter_test/flutter_test.dart';
import 'package:moonfin/data/models/aggregated_item.dart';
import 'package:moonfin/data/services/topshelf_service.dart';
import 'package:server_core/server_core.dart';

/// Names the image and its owner in the URL so a test can say which was chosen.
class _FakeImageApi implements ImageApi {
  @override
  String getPrimaryImageUrl(String itemId, {int? maxWidth, int? maxHeight, String? tag}) => '$itemId/Primary';

  @override
  String getThumbImageUrl(String itemId, {int? maxWidth, String? tag}) => '$itemId/Thumb';

  @override
  String getLogoImageUrl(String itemId, {int? maxWidth, String? tag}) => '$itemId/Logo';

  @override
  String getBackdropImageUrl(String itemId, {int? maxWidth, int? index, String? tag}) => '$itemId/Backdrop';

  @override
  noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

AggregatedItem _item(Map<String, dynamic> raw) => AggregatedItem(id: 'i1', serverId: 's1', rawData: {'Id': 'i1', ...raw});

final _episode = _item({
  'Type': 'Episode',
  'Name': 'The Signal',
  'SeriesName': 'Some Show',
  'SeriesId': 'show1',
  'ParentIndexNumber': 2,
  'IndexNumber': 5,
  'ProductionYear': 2026,
  'RunTimeTicks': 59 * 60 * 10000000,
  'OfficialRating': 'TV-MA',
  'CommunityRating': 8.34,
  'Genres': ['Drama', 'Mystery', 'Crime'],
  'Overview': '  A <b>summary</b>.  ',
  'ImageTags': {'Thumb': 't', 'Primary': 'p'},
  'ParentBackdropItemId': 'show1',
  'ParentBackdropImageTags': ['b'],
  'ParentLogoItemId': 'show1',
  'ParentLogoImageTag': 'l',
  'MediaStreams': [
    {'Type': 'Video', 'Width': 3840, 'Height': 2160, 'VideoRange': 'HDR', 'VideoRangeType': 'DOVIWithHDR10'},
    {'Type': 'Audio', 'Codec': 'eac3', 'DisplayTitle': 'English (Dolby Digital Plus + Atmos 5.1)'},
  ],
});

void main() {
  test('an episode goes under its show, with its facts and badges', () {
    expect(TopShelfService.cardText(_episode), {
      'headline': 'Some Show',
      'episode': 'S2 E5  \u00B7  The Signal',
      'facts': ['2026', '59m', '\u2605 8.3', 'Drama', 'Mystery'],
      'badges': ['TV-MA', '4K', 'Dolby Vision', 'Atmos'],
      'summary': 'A summary.',
    });
  });

  test('a title the server says little about leaves the rest out', () {
    expect(TopShelfService.cardText(_item({'Type': 'Movie', 'Name': 'A Film', 'RunTimeTicks': 0, 'CommunityRating': 0})), {
      'headline': 'A Film',
      'facts': <String>[],
      'badges': <String>[],
    });
  });

  test('an episode uses its show\'s backdrop and logo, not its own small still', () {
    final payload = TopShelfService.itemPayload(_episode, _FakeImageApi());
    expect(payload['imageURL'], 'show1/Backdrop');
    expect(payload['logoURL'], 'show1/Logo');
    expect(payload['title'], 'Some Show - S2:E5 - The Signal');
    expect(payload['playURL'], 'moonfin://play?id=i1&serverId=s1');
  });

  test('a title with no backdrop falls back to its thumb, then its poster', () {
    Map<String, dynamic> payload(Map<String, dynamic> tags) =>
        TopShelfService.itemPayload(_item({'Type': 'Movie', 'Name': 'A Film', 'ImageTags': tags}), _FakeImageApi());
    expect(payload({'Thumb': 't', 'Primary': 'p'})['imageURL'], 'i1/Thumb');
    expect(payload({'Primary': 'p'})['imageURL'], 'i1/Primary');
    expect(payload({}).containsKey('imageURL'), isFalse);
  });

  test('the full record is used when the server sent one', () {
    final row = _item({'Type': 'Movie', 'Name': 'A Film'});
    final full = _item({'Type': 'Movie', 'Name': 'A Film', 'Genres': ['Drama']});
    expect(TopShelfService.itemPayload(row, _FakeImageApi(), details: full)['facts'], ['Drama']);
  });
}
