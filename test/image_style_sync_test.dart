import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:glaze_flutter/features/cloud_sync/services/image_style_sync.dart';
import 'package:glaze_flutter/features/image_gen/image_gen_models.dart';

import 'sync_lifecycle_test.dart' show FakeCloudAdapter;

class _Device {
  _Device(this.styles);
  List<ImageStyle> styles;
  String? library;
  Map<String, String> hashes = {};

  Future<void> sync(FakeCloudAdapter adapter, {bool push = true}) =>
      ImageStyleSync.run(
        adapter: adapter,
        push: push,
        local: styles,
        readBaseline: (id) => id == library ? hashes : {},
        apply: (next, id, accepted) async {
          styles = next;
          library = id;
          hashes = accepted;
        },
        checkCurrent: () {},
        isPublic: (text) => text != 'private-token',
      );
}

void main() {
  const style = ImageStyle(id: 'style-1', name: 'Pearl', value: 'fine lines');

  test('syncs styles by ID and propagates explicit deletion', () async {
    final cloud = FakeCloudAdapter();
    final a = _Device([style]);
    final b = _Device([]);
    await b.sync(cloud, push: false);
    expect(cloud.files, isEmpty);
    await a.sync(cloud);
    expect(cloud.files.keys, [ImageStyleSync.path]);
    final doc = jsonDecode(cloud.files.values.single) as Map<String, dynamic>;
    expect(doc['styles'], [
      {'id': style.id, 'name': style.name, 'value': style.value},
    ]);
    await b.sync(cloud);
    expect(b.styles, [style]);
    expect(cloud.uploadCalls, hasLength(1));
    b.styles = [];
    await b.sync(cloud);
    await a.sync(cloud, push: false);
    expect(a.styles, isEmpty);
    expect(a.hashes, isEmpty);
  });

  test('keeps both edits to the same style and converges', () async {
    final cloud = FakeCloudAdapter();
    final a = _Device([style]);
    final b = _Device([]);
    await a.sync(cloud);
    await b.sync(cloud, push: false);
    a.styles = [style.copyWith(value: 'warm shading')];
    b.styles = [style.copyWith(value: 'blue shadow')];
    await a.sync(cloud);
    await b.sync(cloud);
    await a.sync(cloud, push: false);
    expect(a.styles, b.styles);
    expect(a.styles.first.id, style.id);
    expect(a.styles.map((s) => s.value), ['warm shading', 'blue shadow']);
    expect(a.styles.last.name, contains('conflict'));
  });

  test(
    'malformed remote or private text cannot be overwritten/uploaded',
    () async {
      final cloud = FakeCloudAdapter();
      final device = _Device([style]);
      cloud.files[ImageStyleSync.path] = '{';
      await expectLater(device.sync(cloud), throwsFormatException);
      expect(cloud.files.values.single, '{');
      cloud.files.clear();
      device.styles = [style.copyWith(value: 'private-token')];
      await expectLater(device.sync(cloud), throwsStateError);
      expect(cloud.uploadCalls, isEmpty);
      expect(device.library, isNull);
    },
  );
}
