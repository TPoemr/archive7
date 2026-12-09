import 'package:flutter/material.dart';

import '../../core/state/app_state.dart';
import '../../core/theme/theme_extension.dart';
import '../icons/a7_icons.dart';
import 'archive_media_player.dart';
import 'controls.dart';

class MediaPlaylistItem {
  const MediaPlaylistItem({
    required this.archivePath,
    required this.entryPath,
    required this.name,
    this.size = 0,
  });

  final String archivePath;
  final String entryPath;
  final String name;
  final int size;

  bool get audioOnly {
    final ext = name.split('.').last.toLowerCase();
    return {'mp3', 'm4a', 'aac', 'flac', 'ogg', 'opus', 'wav', 'wma', 'ape'}
        .contains(ext);
  }
}

/// 归档媒体播放列表：上/下一首、自动续播、队列侧栏。
class MediaPlaylistDialog extends StatefulWidget {
  const MediaPlaylistDialog({
    super.key,
    required this.items,
    this.initialIndex = 0,
    this.password,
  });

  final List<MediaPlaylistItem> items;
  final int initialIndex;
  final String? password;

  @override
  State<MediaPlaylistDialog> createState() => _MediaPlaylistDialogState();
}

class _MediaPlaylistDialogState extends State<MediaPlaylistDialog> {
  late int _index = widget.initialIndex.clamp(0, widget.items.length - 1);

  void _move(int delta) {
    final next = _index + delta;
    if (next < 0 || next >= widget.items.length) return;
    setState(() => _index = next);
  }

  @override
  Widget build(BuildContext context) {
    final a7 = context.a7;
    final item = widget.items[_index];
    return Dialog(
      backgroundColor: a7.panel,
      insetPadding: const EdgeInsets.all(28),
      child: SizedBox(
        width: 1040,
        height: 700,
        child: Column(
          children: [
            Container(
              padding: const EdgeInsets.fromLTRB(16, 12, 12, 12),
              decoration: BoxDecoration(
                border: Border(bottom: BorderSide(color: a7.line)),
              ),
              child: Row(
                children: [
                  A7Icon(A7Icons.video, size: 16, color: a7.brand),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      '${item.name}  ·  ${_index + 1}/${widget.items.length}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 13.5,
                        fontWeight: FontWeight.w700,
                        color: a7.t1,
                      ),
                    ),
                  ),
                  IconButton(
                    tooltip: '上一首',
                    onPressed: _index > 0 ? () => _move(-1) : null,
                    icon: const Icon(Icons.skip_previous),
                  ),
                  IconButton(
                    tooltip: '下一首',
                    onPressed: _index < widget.items.length - 1
                        ? () => _move(1)
                        : null,
                    icon: const Icon(Icons.skip_next),
                  ),
                  A7IconButton(
                    icon: A7Icons.x,
                    size: 24,
                    tooltip: '关闭',
                    onTap: () => Navigator.pop(context),
                  ),
                ],
              ),
            ),
            Expanded(
              child: Row(
                children: [
                  Expanded(
                    child: Padding(
                      padding: const EdgeInsets.all(12),
                      child: ArchiveEntryMediaPlayer(
                        key: ValueKey('${item.archivePath}::${item.entryPath}'),
                        archivePath: item.archivePath,
                        entryPath: item.entryPath,
                        title: item.name,
                        password: widget.password,
                        audioOnly: item.audioOnly,
                        onClose: () => Navigator.pop(context),
                        onCompleted: () => _move(1),
                      ),
                    ),
                  ),
                  Container(
                    width: 280,
                    decoration: BoxDecoration(
                      border: Border(left: BorderSide(color: a7.line)),
                      color: a7.panel2,
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Padding(
                          padding: const EdgeInsets.all(12),
                          child: Text(
                            '播放队列 · ${widget.items.length}',
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w600,
                              color: a7.t2,
                            ),
                          ),
                        ),
                        Expanded(
                          child: ListView.builder(
                            itemCount: widget.items.length,
                            itemBuilder: (context, i) {
                              final q = widget.items[i];
                              final active = i == _index;
                              return InkWell(
                                onTap: () => setState(() => _index = i),
                                child: Container(
                                  padding: const EdgeInsets.symmetric(
                                      horizontal: 12, vertical: 9),
                                  color: active ? a7.soft : Colors.transparent,
                                  child: Row(
                                    children: [
                                      A7Icon(
                                        active ? A7Icons.play : A7Icons.file,
                                        size: 12,
                                        color: active ? a7.brand : a7.t3,
                                      ),
                                      const SizedBox(width: 7),
                                      Expanded(
                                        child: Text(
                                          q.name,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                            fontSize: 11,
                                            color: active ? a7.t1 : a7.t3,
                                          ),
                                        ),
                                      ),
                                      Text(
                                        AppState.fmtBytes(q.size),
                                        style: TextStyle(
                                            fontSize: 10, color: a7.t4),
                                      ),
                                    ],
                                  ),
                                ),
                              );
                            },
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}