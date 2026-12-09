import 'package:archive7/core/state/app_state.dart';
import 'package:archive7/core/state/models.dart';
import 'package:archive7/core/state/preferences_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

ArchiveFile _image(String name) => ArchiveFile(
      name: name,
      ext: 'jpg',
      size: '1 KB',
      packed: '1 KB',
      ratio: 0,
      type: 'JPEG 图像',
      date: '',
      crc: '—',
      kind: 'image',
      path: '/tmp',
      color: Colors.blue,
      fullPath: '/tmp/$name.jpg',
    );

void main() {
  test('灯箱在同类型预览之间切换并可关闭重置', () {
    final st = AppState(prefs: PreferencesService.memory());
    addTearDown(st.dispose);
    final files = [_image('a'), _image('b'), _image('c')];
    st.setFiles(files);

    st.openLightbox(
      files[0].fullName,
      path: files[0].fullPath,
      candidates: st.files,
    );
    expect(st.lightboxCount, 3);
    expect(st.lightboxIndex, 0);
    expect(st.canPreviousLightbox, isFalse);
    expect(st.canNextLightbox, isTrue);

    st.navigateLightbox(1);
    expect(st.lightboxPath, files[1].fullPath);
    expect(st.lightboxTitle, files[1].fullName);
    expect(st.lightboxIndex, 1);

    st.navigateLightbox(1);
    expect(st.lightboxPath, files[2].fullPath);
    expect(st.canNextLightbox, isFalse);
    st.navigateLightbox(1);
    expect(st.lightboxPath, files[2].fullPath);

    st.closeLightbox();
    expect(st.lightboxCount, 0);
    expect(st.lightboxIndex, -1);
  });
}
