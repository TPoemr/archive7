import 'dart:convert';
import 'dart:io';

class VolumeInfo {
  final String device;
  final String? mountPoint;
  final String? fsType;
  final String? label;
  final bool removable;

  const VolumeInfo({
    required this.device,
    this.mountPoint,
    this.fsType,
    this.label,
    this.removable = false,
  });

  bool get mounted => mountPoint != null && mountPoint!.isNotEmpty;
}

class VolumeService {
  const VolumeService._();

  static bool get supported => Platform.isLinux;

  static Future<List<VolumeInfo>> list() async {
    if (!supported) return const [];
    try {
      final result = await Process.run(
        'lsblk',
        [
          '-J',
          '-o',
          'NAME,PATH,TYPE,FSTYPE,LABEL,MOUNTPOINT,RM',
        ],
      );
      if (result.exitCode != 0) return const [];
      final root = jsonDecode('${result.stdout}');
      if (root is! Map || root['blockdevices'] is! List) return const [];
      final out = <VolumeInfo>[];
      void walk(dynamic node) {
        if (node is! Map) return;
        final type = node['type']?.toString() ?? '';
        final fs = node['fstype']?.toString();
        if ((type == 'part' || type == 'disk' || type == 'loop') &&
            fs != null &&
            fs.isNotEmpty) {
          out.add(VolumeInfo(
            device: node['path']?.toString() ?? '/dev/${node['name']}',
            mountPoint: node['mountpoint']?.toString(),
            fsType: fs,
            label: node['label']?.toString(),
            removable: node['rm'] == true || node['rm']?.toString() == '1',
          ));
        }
        final children = node['children'];
        if (children is List) {
          for (final child in children) {
            walk(child);
          }
        }
      }

      for (final node in root['blockdevices'] as List) {
        walk(node);
      }
      out.sort((a, b) {
        if (a.mounted != b.mounted) return a.mounted ? -1 : 1;
        return a.device.compareTo(b.device);
      });
      return out;
    } catch (_) {
      return const [];
    }
  }

  static Future<void> mount(String device) async {
    final result = await Process.run('udisksctl', ['mount', '-b', device]);
    if (result.exitCode != 0) {
      throw ProcessException('udisksctl', ['mount', '-b', device],
          '${result.stderr}', result.exitCode);
    }
  }

  static Future<void> unmount(String device) async {
    final result = await Process.run('udisksctl', ['unmount', '-b', device]);
    if (result.exitCode != 0) {
      throw ProcessException('udisksctl', ['unmount', '-b', device],
          '${result.stderr}', result.exitCode);
    }
  }
}
