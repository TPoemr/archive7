enum ViewKey {
  home,
  browse,
  enterpriseArchive,
  organization,
  tools,
  tasks,
  insights,
  sync,
  settings
}

class NavItem {
  final ViewKey key;
  final String icon; // A7Icons 名称
  final String title;
  final String short;
  final bool badge;

  const NavItem(this.key, this.icon, this.title, this.short,
      {this.badge = false});
}

const List<NavItem> kNav = [
  NavItem(ViewKey.home, 'grid', '工作台', '工作台'),
  NavItem(ViewKey.browse, 'folder', '文件浏览', '文件'),
  NavItem(ViewKey.enterpriseArchive, 'archive', '专业档案', '档案'),
  NavItem(ViewKey.organization, 'database', '组织中心', '组织'),
  NavItem(ViewKey.tools, 'tools', '工具箱', '工具'),
  NavItem(ViewKey.tasks, 'activity', '任务中心', '任务', badge: true),
  NavItem(ViewKey.insights, 'chart', '数据画像', '画像'),
  NavItem(ViewKey.sync, 'wifi', '同步中心', '同步'),
  NavItem(ViewKey.settings, 'settings', '设置', '设置'),
];

/// 原型 `CRUMB`：面包屑随视图动态更新。
String crumbFor(ViewKey v, {String currentDir = ''}) {
  return breadcrumbPartsFor(v, currentDir: currentDir)
      .map((part) => part.label)
      .join(' / ');
}

class A7BreadcrumbPart {
  const A7BreadcrumbPart({required this.label, this.path});

  final String label;
  final String? path;
}

List<A7BreadcrumbPart> breadcrumbPartsFor(
  ViewKey view, {
  String currentDir = '',
}) {
  if (view == ViewKey.browse && currentDir.isNotEmpty) {
    return _browseCrumbs(currentDir);
  }
  switch (view) {
    case ViewKey.home:
      return const [A7BreadcrumbPart(label: '工作台')];
    case ViewKey.browse:
      return const [
        A7BreadcrumbPart(label: '本地磁盘'),
        A7BreadcrumbPart(label: '文件浏览'),
      ];
    case ViewKey.enterpriseArchive:
      return const [
        A7BreadcrumbPart(label: '工作台'),
        A7BreadcrumbPart(label: '专业档案'),
      ];
    case ViewKey.organization:
      return const [
        A7BreadcrumbPart(label: '工作台'),
        A7BreadcrumbPart(label: '组织中心'),
      ];
    case ViewKey.tools:
      return const [
        A7BreadcrumbPart(label: '工作台'),
        A7BreadcrumbPart(label: '工具箱'),
      ];
    case ViewKey.tasks:
      return const [
        A7BreadcrumbPart(label: '工作台'),
        A7BreadcrumbPart(label: '任务中心'),
      ];
    case ViewKey.insights:
      return const [
        A7BreadcrumbPart(label: '工作台'),
        A7BreadcrumbPart(label: '数据画像'),
      ];
    case ViewKey.sync:
      return const [
        A7BreadcrumbPart(label: '工作台'),
        A7BreadcrumbPart(label: '同步中心'),
      ];
    case ViewKey.settings:
      return const [
        A7BreadcrumbPart(label: '工作台'),
        A7BreadcrumbPart(label: '设置'),
      ];
  }
}

List<A7BreadcrumbPart> _browseCrumbs(String rawPath) {
  final normalized = rawPath.replaceAll('\\', '/');
  final drive = RegExp(r'^([A-Za-z]:)(?:/|$)').firstMatch(normalized);
  final parts = <A7BreadcrumbPart>[];
  String prefix;
  String remainder;
  if (drive != null) {
    final name = drive.group(1)!;
    prefix = '$name/';
    remainder = normalized.substring(drive.group(0)!.length);
    parts.add(A7BreadcrumbPart(
      label: '本地磁盘 ($name)',
      path: prefix,
    ));
  } else if (normalized.startsWith('/')) {
    prefix = '/';
    remainder = normalized.substring(1);
    parts.add(const A7BreadcrumbPart(label: '本地磁盘', path: '/'));
  } else {
    prefix = '';
    remainder = normalized;
    parts.add(const A7BreadcrumbPart(label: '当前目录', path: '.'));
  }
  for (final segment in remainder.split('/')) {
    if (segment.isEmpty) continue;
    prefix = prefix.endsWith('/') ? '$prefix$segment' : '$prefix/$segment';
    parts.add(A7BreadcrumbPart(label: segment, path: prefix));
  }
  return parts;
}
