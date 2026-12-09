import 'package:flutter/material.dart';

import './models.dart';

/// 静态目录数据：工具分组、压缩预设、命令面板条目。
///
/// 这里只保留**真实可用**的静态定义（UI 路由与参数模板）；
/// 曾经存在的假文件列表、假任务、假建议、假归档索引均已删除。
class A7Catalog {
  const A7Catalog._();

  /// 原型 TOOLGROUPS（4 组 13 工具）。
  static const List<ToolGroup> toolGroups = [
    ToolGroup(
      name: '校验与测试',
      color: Color(0xFF5b6cff),
      icon: 'shield',
      tools: [
        ToolItem(
            name: '哈希校验', desc: '计算并比对 MD5 / SHA 校验值', icon: 'hash', cplx: 1),
        ToolItem(name: '基准测试', desc: '测试压缩与解压性能', icon: 'gauge', cplx: 1),
        ToolItem(name: '功能自检', desc: '检查内核与组件完整性', icon: 'shield', cplx: 1),
      ],
    ),
    ToolGroup(
      name: '密码与安全',
      color: Color(0xFFa78bfa),
      icon: 'lock',
      tools: [
        ToolItem(name: '密码本', desc: '管理已保存的归档密码', icon: 'key', cplx: 1),
        ToolItem(name: '密码恢复', desc: '找回加密归档的密码', icon: 'keylock', cplx: 3),
      ],
    ),
    ToolGroup(
      name: '归档处理',
      color: Color(0xFF22d3ee),
      icon: 'layers',
      tools: [
        ToolItem(name: '分卷压缩', desc: '将大文件切分为多个分卷', icon: 'layers', cplx: 2),
        ToolItem(name: '合并分卷', desc: '将分卷合并为完整文件', icon: 'merge', cplx: 2),
        ToolItem(name: '批量解压', desc: '一次处理多个归档并自动分类', icon: 'layers', cplx: 3),
        ToolItem(
            name: '专业归档', desc: '接收、鉴定、编号、验档与入库', icon: 'archive', cplx: 3),
        ToolItem(name: '修复压缩包', desc: '重建损坏归档的文件结构', icon: 'wrench', cplx: 2),
        ToolItem(name: '跨归档搜索', desc: '在多个归档中检索文件', icon: 'searcharc', cplx: 3),
        ToolItem(name: '分享优化', desc: '按平台生成分卷与加密分享链接', icon: 'rocket', cplx: 2),
      ],
    ),
    ToolGroup(
      name: 'USB 与磁盘',
      color: Color(0xFF34d399),
      icon: 'usb',
      tools: [
        ToolItem(
            name: '制作启动盘',
            desc: '将系统镜像写入 U 盘（Linux / Windows）',
            icon: 'upload',
            cplx: 2),
      ],
    ),
    ToolGroup(
      name: '效率与扩展',
      color: Color(0xFFfbbf24),
      icon: 'command',
      tools: [
        ToolItem(
            name: '批处理命令行', desc: '可视化生成 CLI 命令与脚本', icon: 'command', cplx: 2),
        ToolItem(name: '预设市场', desc: '一键采用社区精选压缩方案', icon: 'star', cplx: 1),
      ],
    ),
  ];

  /// 本地压缩预设：每个都携带可直接应用的压缩参数。
  static const List<Preset> presets = [
    Preset(
      name: '源码归档',
      icon: 'code',
      color: Color(0xFF6366f1),
      desc: '源代码 / 工程目录，高压缩率保留完整目录结构',
      fmt: '7z',
      lvl: 6,
      tags: ['7z', 'LZMA2', '解包即用'],
    ),
    Preset(
      name: '照片备份',
      icon: 'image',
      color: Color(0xFFec4899),
      desc: '相机原片长期归档，快速打包优先于极限压缩',
      fmt: 'zip',
      lvl: 3,
      tags: ['ZIP', '无损', '通用'],
    ),
    Preset(
      name: '视频分发',
      icon: 'video',
      color: Color(0xFF0ea5e9),
      desc: '大视频按 2 GB 分卷，便于上传与分发',
      fmt: '7z',
      lvl: 3,
      volumeMb: 2048,
      tags: ['7z', '分卷', '快速'],
    ),
    Preset(
      name: '机密文档',
      icon: 'lock',
      color: Color(0xFFF59e0b),
      desc: '财务 / 合同，AES-256 加密内容与文件名',
      fmt: '7z',
      lvl: 9,
      encryptContent: true,
      encryptNames: true,
      tags: ['AES-256', '隐藏文件名', '高强度'],
    ),
  ];

  /// 原型 COMMANDS（4 组 16 条）。
  static List<CommandItem> commands() => const [
        CommandItem(
            group: '操作',
            icon: 'plus',
            title: '新建压缩包',
            sub: '创建新的归档文件',
            act: 'tool:新建压缩包'),
        CommandItem(
            group: '操作',
            icon: 'archive',
            title: '专业归档',
            sub: '接收、鉴定、编号、验档与入库',
            act: 'tool:专业归档'),
        CommandItem(
            group: '操作',
            icon: 'upload',
            title: '解压缩包',
            sub: '解压到指定位置',
            act: 'tool:解压缩包'),
        CommandItem(
            group: '操作',
            icon: 'searcharc',
            title: '跨归档搜索',
            sub: '在多个归档中检索',
            act: 'tool:跨归档搜索'),
        CommandItem(
            group: '操作',
            icon: 'rocket',
            title: '分享优化',
            sub: '生成分卷与加密分享链接',
            act: 'tool:分享优化'),
        CommandItem(
            group: '工具',
            icon: 'hash',
            title: '哈希校验',
            sub: '计算并比对校验值',
            act: 'tool:哈希校验'),
        CommandItem(
            group: '工具',
            icon: 'gauge',
            title: '基准测试',
            sub: '测试压缩性能',
            act: 'tool:基准测试'),
        CommandItem(
            group: '工具',
            icon: 'wrench',
            title: '修复压缩包',
            sub: '重建损坏归档',
            act: 'tool:修复压缩包'),
        CommandItem(
            group: '工具',
            icon: 'command',
            title: '批处理命令行',
            sub: '生成 CLI 命令与脚本',
            act: 'tool:批处理命令行'),
        CommandItem(
            group: '工具',
            icon: 'star',
            title: '预设市场',
            sub: '采用社区精选方案',
            act: 'tool:预设市场'),
        CommandItem(
            group: '视图',
            icon: 'archive',
            title: '前往专业档案',
            sub: '检索、验档与生成利用包',
            act: 'view:enterpriseArchive'),
        CommandItem(
            group: '视图',
            icon: 'wifi',
            title: '前往同步中心',
            sub: '配置设备与文件夹同步',
            act: 'view:sync'),
        CommandItem(
            group: '视图',
            icon: 'chart',
            title: '前往数据画像',
            sub: '查看归档构成与优化空间',
            act: 'view:insights'),
        CommandItem(
            group: '视图',
            icon: 'activity',
            title: '打开任务中心',
            sub: '查看进行中的任务',
            act: 'view:tasks'),
        CommandItem(
            group: '视图',
            icon: 'tools',
            title: '打开工具箱',
            sub: '浏览全部工具',
            act: 'view:tools'),
        CommandItem(
            group: '设置',
            icon: 'moon',
            title: '切换明暗主题',
            sub: '浅色 / 深色',
            act: 'theme'),
        CommandItem(
            group: '设置',
            icon: 'palette',
            title: '更改强调色',
            sub: '个性化配色',
            act: 'view:settings'),
        CommandItem(
            group: '设置',
            icon: 'contrast',
            title: '切换高对比度',
            sub: '无障碍模式',
            act: 'contrast'),
      ];
}
