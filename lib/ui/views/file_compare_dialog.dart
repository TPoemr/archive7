import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../core/files/file_compare_service.dart';
import '../../core/state/app_state.dart';
import '../../core/theme/theme_extension.dart';

class FileCompareDialog extends StatefulWidget {
  final String left;
  final String right;

  const FileCompareDialog({
    super.key,
    required this.left,
    required this.right,
  });

  @override
  State<FileCompareDialog> createState() => _FileCompareDialogState();
}

class _FileCompareDialogState extends State<FileCompareDialog> {
  late final Future<FileCompareReport> _future =
      const FileCompareService().compare(
        widget.left,
        widget.right,
        maxBytes: context.read<AppState>().compareMaxKb * 1024,
        maxRows: context.read<AppState>().compareMaxRows,
      );

  @override
  Widget build(BuildContext context) {
    final a7 = context.a7;
    return Dialog(
      backgroundColor: Colors.transparent,
      child: Container(
        width: 960,
        height: 680,
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(
          color: a7.panel,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: a7.line),
        ),
        child: FutureBuilder<FileCompareReport>(
          future: _future,
          builder: (context, snapshot) {
            final report = snapshot.data;
            return Column(
              children: [
                Row(
                  children: [
                    Icon(Icons.compare_arrows, color: a7.brand, size: 20),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        report == null
                            ? '正在比较…'
                            : report.identical
                                ? '两个项目一致'
                                : report.directory
                                    ? '目录存在 ${report.entries.length} 项差异'
                                    : '文件内容不同',
                        style: TextStyle(
                          color: a7.t1,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                    IconButton(
                      onPressed: () => Navigator.pop(context),
                      icon: const Icon(Icons.close),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Text(
                  '${widget.left}\n${widget.right}',
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 10,
                    color: a7.t4,
                    fontFamily: 'JetBrains Mono',
                  ),
                ),
                Divider(color: a7.line),
                Expanded(
                  child: snapshot.connectionState != ConnectionState.done
                      ? const Center(child: CircularProgressIndicator())
                      : report == null
                          ? const SizedBox.shrink()
                          : report.error != null
                              ? Center(
                                  child: Text(
                                    report.error!,
                                    style: TextStyle(color: a7.red),
                                  ),
                                )
                              : report.directory
                                  ? _directoryResult(a7, report)
                                  : _fileResult(a7, report),
                ),
              ],
            );
          },
        ),
      ),
    );
  }

  Widget _directoryResult(dynamic a7, FileCompareReport report) {
    if (report.entries.isEmpty) {
      return Center(
        child: Text('目录内容一致', style: TextStyle(color: a7.green)),
      );
    }
    return ListView.separated(
      itemCount: report.entries.length,
      separatorBuilder: (_, __) => Divider(height: 1, color: a7.line2),
      itemBuilder: (context, index) {
        final entry = report.entries[index];
        final color = switch (entry.status) {
          '仅左侧' => a7.cyan,
          '仅右侧' => a7.green,
          _ => a7.amber,
        };
        return ListTile(
          dense: true,
          leading: Icon(Icons.insert_drive_file_outlined, color: color),
          title: Text(entry.relativePath),
          trailing: Text(entry.status, style: TextStyle(color: color)),
        );
      },
    );
  }

  Widget _fileResult(dynamic a7, FileCompareReport report) {
    if (report.unifiedDiff == null || report.unifiedDiff!.isEmpty) {
      if (report.identical) {
        return Center(
          child: Text('二进制内容一致', style: TextStyle(color: a7.green)),
        );
      }
      return Column(
        children: [
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            color: a7.amberSoft,
            child: Row(
              children: [
                Text(
                  '二进制逐字节差异（最多显示前 64 KB、512 个差异位置）',
                  style: TextStyle(color: a7.amber, fontSize: 11),
                ),
              ],
            ),
          ),
          Expanded(
            child: ListView.builder(
              itemCount: report.binaryDiff.length,
              itemBuilder: (_, index) {
                final row = report.binaryDiff[index];
                return Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 14, vertical: 5),
                  decoration: BoxDecoration(
                    border: Border(bottom: BorderSide(color: a7.line2)),
                  ),
                  child: Row(
                    children: [
                      SizedBox(
                        width: 100,
                        child: Text(
                          '0x${row.offset.toRadixString(16).padLeft(8, '0')}',
                          style: TextStyle(
                            fontSize: 11,
                            color: a7.t3,
                            fontFamily: 'JetBrains Mono',
                          ),
                        ),
                      ),
                      Expanded(
                        child: SelectableText(
                          '左 ${_hex(row.left)}   右 ${_hex(row.right)}',
                          style: TextStyle(
                            fontSize: 11,
                            color: a7.t1,
                            fontFamily: 'JetBrains Mono',
                          ),
                        ),
                      ),
                    ],
                  ),
                );
              },
            ),
          ),
        ],
      );
    }
    return SingleChildScrollView(
      padding: const EdgeInsets.all(12),
      child: SelectableText(
        report.unifiedDiff!,
        style: TextStyle(
          fontSize: 11,
          height: 1.45,
          color: a7.t2,
          fontFamily: 'JetBrains Mono',
        ),
      ),
    );
  }

  static String _hex(int? value) =>
      value == null ? 'EOF' : '0x${value.toRadixString(16).padLeft(2, '0')}';
}
