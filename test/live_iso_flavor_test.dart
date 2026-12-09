import 'package:archive7/core/usb/live_iso_flavor.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('Live ISO 风味识别', () {
    test('Ubuntu / Mint：casper + grub.cfg', () {
      final entries = <(String, int)>[
        ('casper/vmlinuz', 1),
        ('casper/initrd', 1),
        ('boot/grub/grub.cfg', 1),
      ];
      expect(detectLiveFlavor(entries)?.id, 'ubuntu');
    });

    test('Debian：live + grub.cfg', () {
      final entries = <(String, int)>[
        ('live/vmlinuz', 1),
        ('live/initrd.img', 1),
        ('boot/grub/grub.cfg', 1),
      ];
      final flavor = detectLiveFlavor(entries);
      expect(flavor?.id, 'debian');
      expect(flavor?.volumeLabel, 'persistence');
      expect(flavor?.confName, 'persistence.conf');
    });

    test('Fedora / openSUSE / Arch 保持 dd 降级', () {
      expect(
        detectLiveFlavor([
          ('images/install.img', 1),
          ('boot/grub2/grub.cfg', 1),
        ]),
        isNull,
      );
      expect(
        detectLiveFlavor([
          ('casper/vmlinuz', 1),
          ('boot/grub/grub.cfg', 1),
        ], supportsUefi: false),
        isNull,
      );
    });
  });

  group('GRUB 持久化参数注入', () {
    test('Ubuntu 锚点按 linux 行注入 persistent，且幂等', () {
      const cfg = '''menuentry "Ubuntu" {
  linux /casper/vmlinuz boot=casper quiet
  initrd /casper/initrd
}
menuentry "Other" {
  linux /vmlinuz root=/dev/sda1
}
''';
      final once = injectPersistence(cfg, ubuntuLiveFlavor);
      expect(once, contains('boot=casper quiet persistent'));
      expect(once, isNot(contains('root=/dev/sda1 persistent')));
      expect(injectPersistence(once, ubuntuLiveFlavor), once);
    });

    test('Debian boot=live 注入 persistence', () {
      const cfg = 'menuentry "Debian" {\n'
          '  linux /live/vmlinuz boot=live components quiet\n'
          '}\n';
      expect(injectPersistence(cfg, debianLiveFlavor),
          contains('boot=live components quiet persistence'));
    });

    test('Mint 的 file=/cdrom/preseed 锚点也能命中', () {
      const cfg = '  linux /casper/vmlinuz file=/cdrom/preseed/mint.seed quiet';
      expect(injectPersistence(cfg, ubuntuLiveFlavor),
          contains('file=/cdrom/preseed/mint.seed quiet persistent'));
    });
  });
}
