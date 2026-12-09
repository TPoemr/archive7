import 'dart:async';

import 'package:flutter/material.dart';

import '../../core/files/archive_media_stream.dart';
import 'media_player_view.dart';

/// 归档内媒体播放器：HTTP 流式喂给 media_kit，不再等待整文件提取。
class ArchiveEntryMediaPlayer extends StatefulWidget {
  const ArchiveEntryMediaPlayer({
    super.key,
    required this.archivePath,
    required this.entryPath,
    required this.title,
    this.password,
    this.audioOnly = false,
    this.onClose,
    this.onCompleted,
  });

  final String archivePath;
  final String entryPath;
  final String title;
  final String? password;
  final bool audioOnly;
  final VoidCallback? onClose;
  final VoidCallback? onCompleted;

  @override
  State<ArchiveEntryMediaPlayer> createState() =>
      _ArchiveEntryMediaPlayerState();
}

class _ArchiveEntryMediaPlayerState extends State<ArchiveEntryMediaPlayer> {
  ArchiveMediaStream? _stream;
  String? _error;
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _open();
  }

  Future<void> _open() async {
    try {
      final stream = await ArchiveMediaStream.open(
        widget.archivePath,
        widget.entryPath,
        password: widget.password,
      );
      if (!mounted) {
        await stream.close();
        return;
      }
      setState(() {
        _stream = stream;
        _loading = false;
      });
    } catch (e) {
      if (mounted) {
        setState(() {
          _error = '$e';
          _loading = false;
        });
      }
    }
  }

  @override
  void dispose() {
    unawaited(_stream?.close());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (_loading) {
      return const Center(
        child: SizedBox(
          width: 22,
          height: 22,
          child: CircularProgressIndicator(strokeWidth: 2),
        ),
      );
    }
    if (_error != null) {
      return Center(
        child: Text(
          '流式播放启动失败：$_error',
          textAlign: TextAlign.center,
          style: const TextStyle(fontSize: 12),
        ),
      );
    }
    final stream = _stream!;
    return Column(
      children: [
        A7MediaPlayer(
          path: stream.url.toString(),
          title: widget.title,
          audioOnly: widget.audioOnly,
          onClose: widget.onClose,
          onCompleted: widget.onCompleted,
          onError: (message) {
            if (mounted) setState(() => _error = message);
          },
        ),
        const Padding(
          padding: EdgeInsets.only(top: 6),
          child: Text(
            '流式模式：首次播放边解压边传输；缓存完成后可拖动进度 seek。',
            style: TextStyle(fontSize: 10.5),
          ),
        ),
      ],
    );
  }
}