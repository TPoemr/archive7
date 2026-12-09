import 'dart:async';

import 'package:flutter/material.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';

import '../../core/files/system_open_service.dart';

/// 基于 libmpv 的真实内嵌音视频播放器。
///
/// 视频由 media_kit 的原生纹理输出；音频使用同一播放内核并显示
/// 可拖动进度、播放/暂停、倍速与音量控制。文件始终从真实磁盘路径读取。
class A7MediaPlayer extends StatefulWidget {
  final String path;
  final String title;
  final bool audioOnly;
  final VoidCallback? onClose;
  final void Function(String message)? onError;
  final VoidCallback? onCompleted;
  final Player Function(PlayerConfiguration configuration)? playerFactory;

  const A7MediaPlayer({
    super.key,
    required this.path,
    required this.title,
    required this.audioOnly,
    this.onClose,
    this.onError,
    this.onCompleted,
    this.playerFactory,
  });

  @override
  State<A7MediaPlayer> createState() => _A7MediaPlayerState();
}

class _A7MediaPlayerState extends State<A7MediaPlayer> {
  Player? _player;
  VideoController? _videoController;
  String? _error;
  bool _ready = false;
  Duration _position = Duration.zero;
  Duration _duration = Duration.zero;
  bool _playing = false;
  bool _buffering = false;
  double _volume = 100;
  double _rate = 1;
  final List<StreamSubscription<dynamic>> _subscriptions = [];

  @override
  void initState() {
    super.initState();
    _initializePlayer();
  }

  @override
  void didUpdateWidget(covariant A7MediaPlayer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.path != widget.path ||
        oldWidget.audioOnly != widget.audioOnly) {
      _releasePlayer();
      _error = null;
      _ready = false;
      _position = Duration.zero;
      _duration = Duration.zero;
      _playing = false;
      _buffering = false;
      _volume = 100;
      _rate = 1;
      _initializePlayer();
    }
  }

  void _initializePlayer() {
    try {
      const configuration = PlayerConfiguration(title: 'ARCHIVE 7');
      final player = widget.playerFactory?.call(configuration) ??
          Player(configuration: configuration);
      _player = player;
      if (!widget.audioOnly) {
        _videoController = VideoController(
          player,
          configuration: const VideoControllerConfiguration(
            enableHardwareAcceleration: true,
          ),
        );
      }
      _subscriptions
        ..add(player.stream.position.listen((value) {
          if (_isCurrentPlayer(player)) setState(() => _position = value);
        }))
        ..add(player.stream.duration.listen((value) {
          if (_isCurrentPlayer(player)) setState(() => _duration = value);
        }))
        ..add(player.stream.completed.listen((value) {
          if (value && _isCurrentPlayer(player)) widget.onCompleted?.call();
        }))
        ..add(player.stream.playing.listen((value) {
          if (_isCurrentPlayer(player)) setState(() => _playing = value);
        }))
        ..add(player.stream.buffering.listen((value) {
          if (_isCurrentPlayer(player)) setState(() => _buffering = value);
        }))
        ..add(player.stream.volume.listen((value) {
          if (_isCurrentPlayer(player)) setState(() => _volume = value);
        }))
        ..add(player.stream.rate.listen((value) {
          if (_isCurrentPlayer(player)) setState(() => _rate = value);
        }))
        ..add(player.stream.error.listen((value) {
          if (!_isCurrentPlayer(player) || value.trim().isEmpty) return;
          setState(() => _error = value);
          widget.onError?.call(value);
        }));
      unawaited(_open(player, widget.path));
    } catch (e) {
      _releasePlayer();
      _error = '内嵌播放后端不可用：$e';
      _ready = true;
      widget.onError?.call(_error!);
    }
  }

  bool _isCurrentPlayer(Player player) => mounted && identical(_player, player);

  Future<void> _open(Player player, String path) async {
    try {
      await player.open(
        Media(Uri.file(path).toString()),
        play: true,
      );
      if (!_isCurrentPlayer(player) || widget.path != path) return;
      setState(() => _ready = true);
    } catch (e) {
      if (!_isCurrentPlayer(player) || widget.path != path) return;
      setState(() {
        _error = '播放器无法打开该媒体：$e';
        _ready = true;
      });
      widget.onError?.call('$e');
    }
  }

  void _releasePlayer() {
    for (final subscription in _subscriptions) {
      unawaited(subscription.cancel());
    }
    _subscriptions.clear();
    final player = _player;
    _player = null;
    _videoController = null;
    if (player != null) unawaited(player.dispose());
  }

  @override
  void dispose() {
    _releasePlayer();
    super.dispose();
  }

  Future<void> _openSystem() async {
    try {
      await SystemOpenService.open(widget.path);
    } catch (e) {
      widget.onError?.call('系统播放器打开失败：$e');
    }
  }

  @override
  Widget build(BuildContext context) {
    return ColoredBox(
      color: const Color(0xFF07090D),
      child: Column(
        children: [
          _header(context),
          Expanded(
            child: Stack(
              children: [
                if (widget.audioOnly)
                  _audioStage(context)
                else if (_videoController != null)
                  Video(
                    controller: _videoController!,
                    fill: const Color(0xFF07090D),
                    controls: AdaptiveVideoControls,
                  ),
                if (!_ready)
                  const Center(
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: Colors.white54,
                    ),
                  ),
                if (_buffering && _ready)
                  const Positioned(
                    top: 12,
                    right: 12,
                    child: SizedBox(
                      height: 16,
                      width: 16,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: Colors.white54,
                      ),
                    ),
                  ),
                if (_error != null) _errorPanel(context, _error!),
              ],
            ),
          ),
          if (widget.audioOnly) _audioControls(context),
        ],
      ),
    );
  }

  Widget _header(BuildContext context) {
    return Container(
      height: 48,
      padding: const EdgeInsets.symmetric(horizontal: 12),
      color: const Color(0xE612161F),
      child: Row(
        children: [
          Icon(
            widget.audioOnly ? Icons.audiotrack : Icons.movie_outlined,
            color: Colors.white70,
            size: 18,
          ),
          const SizedBox(width: 9),
          Expanded(
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  widget.title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 12.5,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                Text(
                  widget.path,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: Colors.white38,
                    fontSize: 9.5,
                    fontFamily: 'JetBrains Mono',
                    fontFamilyFallback: ['monospace'],
                  ),
                ),
              ],
            ),
          ),
          IconButton(
            tooltip: '用系统播放器打开',
            onPressed: _openSystem,
            icon:
                const Icon(Icons.open_in_new, color: Colors.white70, size: 18),
          ),
          if (widget.onClose != null)
            IconButton(
              tooltip: '关闭',
              onPressed: widget.onClose,
              icon: const Icon(Icons.close, color: Colors.white70, size: 18),
            ),
        ],
      ),
    );
  }

  Widget _audioStage(BuildContext context) {
    return Center(
      child: Container(
        width: 280,
        padding: const EdgeInsets.all(28),
        decoration: BoxDecoration(
          gradient: const LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [Color(0xFF6C63FF), Color(0xFF1F2450)],
          ),
          borderRadius: BorderRadius.circular(22),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              _buffering ? Icons.graphic_eq : Icons.album_outlined,
              size: 82,
              color: Colors.white70,
            ),
            const SizedBox(height: 16),
            Text(
              widget.title,
              textAlign: TextAlign.center,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                color: Colors.white,
                fontSize: 15,
                fontWeight: FontWeight.w700,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _audioControls(BuildContext context) {
    final maxMs = _duration.inMilliseconds <= 0
        ? 1.0
        : _duration.inMilliseconds.toDouble();
    final posMs =
        _position.inMilliseconds.clamp(0, _duration.inMilliseconds).toDouble();
    return Container(
      padding: const EdgeInsets.fromLTRB(18, 6, 18, 14),
      color: const Color(0xFF12161F),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Slider(
            value: posMs,
            max: maxMs,
            onChanged: _duration.inMilliseconds <= 0
                ? null
                : (value) =>
                    _player?.seek(Duration(milliseconds: value.round())),
          ),
          Row(
            children: [
              Text(
                _durationLabel(_position),
                style: const TextStyle(
                  color: Colors.white54,
                  fontSize: 10,
                  fontFamily: 'JetBrains Mono',
                ),
              ),
              const SizedBox(width: 12),
              IconButton(
                tooltip: _playing ? '暂停' : '播放',
                onPressed: _player?.playOrPause,
                icon: Icon(
                  _playing ? Icons.pause_circle_filled : Icons.play_circle_fill,
                  color: Colors.white,
                  size: 34,
                ),
              ),
              const Spacer(),
              DropdownButtonHideUnderline(
                child: DropdownButton<double>(
                  value: _rate,
                  dropdownColor: const Color(0xFF1A1F2B),
                  style: const TextStyle(color: Colors.white70, fontSize: 11),
                  items: const [0.5, 0.75, 1.0, 1.25, 1.5, 2.0]
                      .map((v) => DropdownMenuItem(
                            value: v,
                            child: Text('${v}x'),
                          ))
                      .toList(),
                  onChanged: (v) {
                    if (v != null) _player?.setRate(v);
                  },
                ),
              ),
              Icon(
                _volume == 0 ? Icons.volume_off : Icons.volume_up,
                color: Colors.white54,
                size: 18,
              ),
              SizedBox(
                width: 90,
                child: Slider(
                  value: _volume.clamp(0, 100),
                  max: 100,
                  onChanged: (v) => _player?.setVolume(v),
                ),
              ),
              Text(
                _durationLabel(_duration),
                style: const TextStyle(
                  color: Colors.white54,
                  fontSize: 10,
                  fontFamily: 'JetBrains Mono',
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _errorPanel(BuildContext context, String error) {
    return Positioned.fill(
      child: ColoredBox(
        color: const Color(0xE607090D),
        child: Center(
          child: Container(
            width: 430,
            padding: const EdgeInsets.all(20),
            decoration: BoxDecoration(
              color: const Color(0xFF171B25),
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: Colors.white12),
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Icon(Icons.error_outline,
                    color: Color(0xFFFFB020), size: 28),
                const SizedBox(height: 10),
                const Text(
                  '内嵌播放失败',
                  style: TextStyle(
                    color: Colors.white,
                    fontWeight: FontWeight.w700,
                    fontSize: 14,
                  ),
                ),
                const SizedBox(height: 8),
                Text(
                  error,
                  textAlign: TextAlign.center,
                  maxLines: 5,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: Colors.white54,
                    fontSize: 10.5,
                    height: 1.5,
                  ),
                ),
                const SizedBox(height: 14),
                FilledButton.icon(
                  onPressed: _openSystem,
                  icon: const Icon(Icons.open_in_new, size: 16),
                  label: const Text('用系统播放器打开'),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  static String _durationLabel(Duration value) {
    final total = value.inSeconds.clamp(0, 24 * 60 * 60);
    final hours = total ~/ 3600;
    final minutes = (total % 3600) ~/ 60;
    final seconds = total % 60;
    if (hours > 0) {
      return '${hours.toString().padLeft(2, '0')}:'
          '${minutes.toString().padLeft(2, '0')}:'
          '${seconds.toString().padLeft(2, '0')}';
    }
    return '${minutes.toString().padLeft(2, '0')}:'
        '${seconds.toString().padLeft(2, '0')}';
  }
}
