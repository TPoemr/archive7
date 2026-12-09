import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../core/archive/archive_models.dart';
import '../../core/state/app_state.dart';
import '../../core/theme/theme_extension.dart';
import 'wizard_blocks.dart';
import 'wizard_field.dart';
import 'wizard_spec.dart';

WizardSpec enterpriseArchiveWizard() => WizardSpec(
      name: '专业归档',
      cplx: 3,
      sub: '接收、鉴定、编号、著录、验档与入库',
      steps: [
        WizardStep(
          title: '接收材料',
          sub: '选择需要归档的文件或目录',
          next: '下一步',
          canAdvance: (values) => values.paths('f').isNotEmpty,
          blockedHint: (_) => '请先选择要归档的文件或目录',
          body: (context, values, onChanged) {
            final field =
                A7Field(context: context, values: values, onChanged: onChanged);
            return Column(
              children: [
                field.pick('f', '接收目录或材料', allowDirectory: true),
                const SizedBox(height: 14),
                field.note('选择一个目录即可批量接收其中全部文件。源文件只读，入库不会移动、覆盖或删除原始材料。'),
              ],
            );
          },
        ),
        WizardStep(
          title: '鉴定与分类',
          sub: '确认档案类别、访问级别与保管建议',
          next: '下一步',
          body: (context, values, onChanged) {
            final field =
                A7Field(context: context, values: values, onChanged: onChanged);
            return Column(
              children: [
                field.text('category', '档案类别', '如：合同、财务、会议、项目'),
                const SizedBox(height: 14),
                field.select('retention', '保管期限建议', _retentionLabels,
                    _retentionLabels.first),
                const SizedBox(height: 12),
                field.note('分类和期限是智能建议，最终以你确认的结果为准；本版不会自动销毁。'),
              ],
            );
          },
        ),
        WizardStep(
          title: '整理与编号',
          sub: '建立全宗、系列和件层级，生成稳定档号',
          next: '下一步',
          body: (context, values, onChanged) {
            final field =
                A7Field(context: context, values: values, onChanged: onChanged);
            final fonds = values.get('fondsCode') ?? 'F0001';
            final series = values.get('seriesCode') ?? 'S001';
            return Column(
              children: [
                field.text('fondsCode', '全宗号', 'F0001', initial: 'F0001'),
                const SizedBox(height: 14),
                field.text('seriesCode', '系列号', 'S001', initial: 'S001'),
                const SizedBox(height: 12),
                Container(
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: context.a7.soft,
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(color: context.a7.line),
                  ),
                  child: Row(
                    children: [
                      Icon(Icons.tag_outlined,
                          size: 16, color: context.a7.brand),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          '档号预览：$fonds/$series/######',
                          style:
                              TextStyle(fontSize: 11.5, color: context.a7.t2),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            );
          },
        ),
        WizardStep(
          title: '元数据与权限',
          sub: '补充题名、责任者、日期、关键词和访问权限',
          next: '下一步',
          canAdvance: (values) => (values.get('title') ?? '').trim().isNotEmpty,
          blockedHint: (_) => '请填写档案题名',
          body: (context, values, onChanged) {
            final field =
                A7Field(context: context, values: values, onChanged: onChanged);
            return Column(
              children: [
                field.text('title', '档案题名', '必填'),
                const SizedBox(height: 14),
                field.text('creator', '责任者', '部门、个人或形成单位'),
                const SizedBox(height: 14),
                field.text('date', '形成日期', 'YYYY 或 YYYY-MM-DD'),
                const SizedBox(height: 14),
                field.text('keywords', '关键词', '使用逗号分隔'),
                const SizedBox(height: 14),
                field.text('description', '范围与内容', '简要说明档案内容'),
                const SizedBox(height: 14),
                field.select(
                    'access', '访问级别', _accessLabels, _accessLabels.first),
              ],
            );
          },
        ),
        WizardStep(
          title: '预检确认',
          sub: '核对文件清单、重复项、校验和与风险提示',
          next: '开始入库',
          confirm: true,
          canAdvance: _preflightCanAdvance,
          blockedHint: (values) => _preflightBlockedHint(values),
          body: (context, values, onChanged) => _ArchivePreflightBody(
            values: values,
            onChanged: onChanged,
          ),
          onConfirm: (context, values) async {
            final state = context.read<AppState>();
            final repository = state.archivePlatform.repositories.first;
            final request = ArchiveIngestRequest(
              repositoryId: repository.id,
              accessionTitle: values.get('title') ?? '未命名归档',
              source: values.paths('f').first,
              category: values.get('category') ?? '未分类',
              fondsCode: values.get('fondsCode') ?? 'F0001',
              seriesCode: values.get('seriesCode') ?? 'S001',
              title: values.get('title') ?? '未命名归档',
              description: values.get('description') ?? '',
              creator: values.get('creator') ?? '',
              date: values.get('date') ?? '',
              keywords: values.get('keywords') ?? '',
              accessLevel: _accessFromLabel(values.get('access')),
              actor: state.archivePlatform.currentRole.name,
              retention: values.get('retention') ?? '',
              acknowledgeDegraded: values.get('__preflightAck') == '1',
              requireAntivirus: values.get('__preflightRequireAv') == '1',
            );
            final task = await state.startArchiveIngest(request);
            values.setValue('__task', task.id);
            values.setValue('__result', '');
            values.setValue('__failed', '0');
            values.setValue('__cancelled', '0');
          },
        ),
        WizardStep(
          title: '正在入库',
          sub: '正在进行固定校验、AIP 封装和独立验档',
          progress: true,
          body: (context, values, onChanged) => A7WizardBlocks.progressBody(
              context,
              taskId: values.get('__task')),
        ),
        WizardStep(
          title: '归档完成',
          sub: 'AIP 已提交，验档报告与审计记录已生成',
          result: true,
          body: (context, values, onChanged) => A7WizardBlocks.resultBlock(
            context,
            '专业归档完成',
            values.get('__result') ?? 'AIP 已提交并独立验档通过',
          ),
        ),
      ],
    );

const _accessLabels = ['内部', '受限', '秘密', '公开'];
const _retentionLabels = ['长期保管', '10 年', '5 年', '1 年'];

AccessLevel _accessFromLabel(String? label) => switch (label) {
      '公开' => AccessLevel.public,
      '秘密' => AccessLevel.confidential,
      '受限' => AccessLevel.restricted,
      _ => AccessLevel.internal,
    };

bool _preflightCanAdvance(WizardValues values) {
  if (values.get('__preflightReady') != '1') return false;
  if (values.get('__preflightBlocked') == '1') return false;
  if (values.get('__preflightDegraded') == '1' &&
      values.get('__preflightAck') != '1') {
    return false;
  }
  if (values.get('__preflightRequireAv') == '1' &&
      values.get('__preflightAvScanned') != '1') {
    return false;
  }
  return true;
}

String _preflightBlockedHint(WizardValues values) {
  final error = values.get('__preflightError') ?? '';
  if (error.isNotEmpty) return error;
  if (values.get('__preflightBlocked') == '1') {
    return values.get('__preflightBlockingReasons') ?? '安全预检未通过';
  }
  if (values.get('__preflightDegraded') == '1' &&
      values.get('__preflightAck') != '1') {
    return '存在未完成的检测，请确认降级风险后继续';
  }
  if (values.get('__preflightRequireAv') == '1' &&
      values.get('__preflightAvScanned') != '1') {
    return '已要求病毒扫描，但当前未完成 ClamAV 扫描';
  }
  return '正在预检，请稍候';
}

String _bytes(int value) => AppState.fmtBytes(value);

class _ArchivePreflightBody extends StatefulWidget {
  const _ArchivePreflightBody({required this.values, required this.onChanged});

  final WizardValues values;
  final VoidCallback onChanged;

  @override
  State<_ArchivePreflightBody> createState() => _ArchivePreflightBodyState();
}

class _ArchivePreflightBodyState extends State<_ArchivePreflightBody> {
  Future<void>? _future;

  @override
  void initState() {
    super.initState();
    _future = _run();
  }

  Future<void> _run() async {
    widget.values.setValue('__preflightReady', '0');
    widget.values.setValue('__preflightError', '');
    widget.values.setValue('__preflightAck', '0');
    widget.values.setValue('__preflightRequireAv', '0');
    try {
      final state = context.read<AppState>();
      final report = await state.preflightArchive(widget.values.paths('f'));
      if (!mounted) return;
      widget.values.setValue('__preflightReady', '1');
      widget.values.setValue('__preflightBlocked', report.blocked ? '1' : '0');
      widget.values
          .setValue('__preflightDegraded', report.degraded ? '1' : '0');
      widget.values.setValue(
          '__preflightAvScanned', report.antivirusScanned ? '1' : '0');
      widget.values.setValue(
          '__preflightBlockingReasons', report.blockingReasons.join('\n'));
      widget.values.setValue(
        '__preflightSummary',
        '${report.files.length} 个文件 · ${_bytes(report.totalBytes)} · '
            '${report.assessments.map((item) => item.formatName).toSet().length} 种格式 · '
            '${switch (report.trustState) {
          ArchiveTrustState.verified => '检测完成',
          ArchiveTrustState.degraded => '部分检测未完成',
          ArchiveTrustState.blocked => '安全阻断',
          ArchiveTrustState.legacyUnassessed => '未评估',
        }}',
      );
      final formats = report.assessments
          .map((item) => '${item.formatName}：${item.risk.name}')
          .toSet()
          .join('\n');
      widget.values.setValue(
          '__preflightWarnings',
          [formats, ...report.warnings]
              .where((item) => item.isNotEmpty)
              .join('\n'));
      widget.onChanged();
    } catch (error) {
      if (!mounted) return;
      widget.values.setValue('__preflightError', '$error');
      widget.onChanged();
    }
  }

  @override
  Widget build(BuildContext context) {
    final a7 = context.a7;
    return FutureBuilder<void>(
      future: _future,
      builder: (context, snapshot) {
        if (snapshot.connectionState != ConnectionState.done) {
          return const Center(
            child: SizedBox(
              width: 22,
              height: 22,
              child: CircularProgressIndicator(strokeWidth: 2),
            ),
          );
        }
        final error = widget.values.get('__preflightError') ?? '';
        final blocked = widget.values.get('__preflightBlocked') == '1';
        final degraded = widget.values.get('__preflightDegraded') == '1';
        if (error.isNotEmpty) {
          return Container(
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              color: a7.amberSoft,
              borderRadius: BorderRadius.circular(9),
              border: Border.all(color: a7.amber.withValues(alpha: 0.4)),
            ),
            child: Text(error, style: TextStyle(fontSize: 12, color: a7.amber)),
          );
        }
        return Container(
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            color: a7.panel2,
            borderRadius: BorderRadius.circular(9),
            border: Border.all(color: a7.line),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Icon(
                    blocked
                        ? Icons.block_outlined
                        : (degraded
                            ? Icons.warning_amber_rounded
                            : Icons.verified_outlined),
                    size: 18,
                    color:
                        blocked ? a7.amber : (degraded ? a7.amber : a7.green),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      widget.values.get('__preflightSummary') ?? '预检完成',
                      style: TextStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w600,
                          color: a7.t1),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              Text(
                '将通过流式 SHA-256 生成不可变 AIP，并独立重算清单校验。原始文件保持不变。',
                style: TextStyle(fontSize: 11.5, color: a7.t3),
              ),
              if (blocked) ...[
                const SizedBox(height: 10),
                Text(
                  widget.values.get('__preflightBlockingReasons') ?? '安全预检未通过',
                  style: TextStyle(fontSize: 11.5, color: a7.amber),
                ),
              ],
              if (degraded) ...[
                const SizedBox(height: 8),
                CheckboxListTile(
                  contentPadding: EdgeInsets.zero,
                  dense: true,
                  controlAffinity: ListTileControlAffinity.leading,
                  title: const Text('确认降级风险', style: TextStyle(fontSize: 11.5)),
                  subtitle: const Text('部分格式或病毒检测未完成，不等于安全通过',
                      style: TextStyle(fontSize: 10.5)),
                  value: widget.values.get('__preflightAck') == '1',
                  onChanged: (value) {
                    widget.values
                        .setValue('__preflightAck', value == true ? '1' : '0');
                    widget.onChanged();
                  },
                ),
                CheckboxListTile(
                  contentPadding: EdgeInsets.zero,
                  dense: true,
                  controlAffinity: ListTileControlAffinity.leading,
                  title: const Text('强制要求 ClamAV 扫描',
                      style: TextStyle(fontSize: 11.5)),
                  value: widget.values.get('__preflightRequireAv') == '1',
                  onChanged: (value) {
                    widget.values.setValue(
                        '__preflightRequireAv', value == true ? '1' : '0');
                    widget.onChanged();
                  },
                ),
              ],
              if ((widget.values.get('__preflightWarnings') ?? '')
                  .isNotEmpty) ...[
                const SizedBox(height: 10),
                Text(
                  widget.values.get('__preflightWarnings')!,
                  style: TextStyle(fontSize: 11, color: a7.amber),
                ),
              ],
            ],
          ),
        );
      },
    );
  }
}
