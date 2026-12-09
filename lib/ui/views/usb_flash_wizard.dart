import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../core/state/app_state.dart';

import '../../core/diagnostics/device_report.dart';
import '../../core/download/iso_download_service.dart';
import '../../core/search/bundled_tool_resolver.dart';
import '../../core/security/uefi_media_validator.dart';
import '../../core/theme/theme_extension.dart';
import '../../core/usb/flash_log.dart';
import '../../core/usb/flash_mode.dart';
import '../../core/usb/smart_check.dart';
import '../../core/usb/flash_target.dart';
import '../../core/usb/usb_device.dart';
import '../../core/usb/usb_device_service.dart';
import '../../core/usb/usb_flash_service.dart';
import '../../core/usb/wim_edition.dart';
import '../../core/usb/windows_experience.dart';
import '../widgets/file_picker_dialog.dart';
import '../widgets/iso_download_dialog.dart';

/// 制作 USB 启动盘向导。
///
/// 布局与批量解压等既有向导统一：左侧垂直步骤栏 + 右侧内容区 +
/// 底部全宽主按钮。五步流程：选择镜像 → 选择设备 → 确认写入 →
/// 正在写入 → 完成。
///
/// 全部破坏性操作经 helper 白名单执行；防呆三重防线：
/// 1. 目标只列可移动且非系统盘的设备；
/// 2. 确认页要求手动输入设备节点末段（如 `sdb`）；
/// 3. 写入使用容量数字进度，写入完成后自动读回校验（dd 模式）。
class UsbFlashWizardDialog extends StatefulWidget {
  final String? initialImagePath;
  final Future<UsbEnumeration> Function()? deviceLoader;
  final Future<FlashModeResult> Function(String path)? modeDetector;
  final FlashEngineConfig? engineConfig;

  const UsbFlashWizardDialog({
    super.key,
    this.initialImagePath,
    this.deviceLoader,
    this.modeDetector,
    this.engineConfig,
  });

  static Future<void> show(BuildContext context, {String? initialImagePath}) {
    return showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => UsbFlashWizardDialog(initialImagePath: initialImagePath),
    );
  }

  @override
  State<UsbFlashWizardDialog> createState() => _UsbFlashWizardDialogState();
}

enum _Step { pickImage, pickDevice, confirm, writing, result }

/// 扫描结果本身是否构成需要用户确认的风险（与是否勾选无关）。
bool hasUefiRisk(UefiValidationReport? report) {
  if (report == null) return false;
  if (report.revokedCount > 0) return true;
  return report.errors.isNotEmpty &&
      !report.errors.every((e) => e.startsWith('ISO 中未发现 EFI 引导文件'));
}

/// 风险已发现且用户尚未勾选确认时，禁止继续写入。
///
/// 拆成纯函数是为了单测覆盖「撤销命中 + 勾选后解锁」这条路径；
/// 之前按钮只判断报告、从不读取勾选值，导致确认框形同虚设。
bool needsUefiRiskAcknowledgement(
  UefiValidationReport? report,
  bool acknowledged,
) =>
    !acknowledged && hasUefiRisk(report);

/// WTG/VHD 的引导链无法在无 Windows 环境中闭环验证，写入前必须显式确认
/// 用户已准备 UEFI 真机验收。
bool needsWtgAcceptance(bool portableWindowsMode, bool acknowledged) =>
    portableWindowsMode && !acknowledged;

bool canStartFlashWrite(
  UsbDisk? target,
  FlashModeResult? mode, {
  bool nonBootMode = false,
  bool freedosMode = false,
}) =>
    target != null && (mode != null || nonBootMode || freedosMode);

const uefiSecurityExplanation = 'Secure Boot 的 DBX 撤销列表由微软维护，Ubuntu 等发行版也共用；'
    '这里检查镜像内 shim、GRUB 等 EFI 文件的哈希、签名与 SBAT/SVN。';

class _UsbFlashWizardDialogState extends State<UsbFlashWizardDialog> {
  _Step _step = _Step.pickImage;
  String _imagePath = '';
  FlashModeResult? _mode;
  FlashTargetChoice? _target;
  bool _detecting = false;
  List<UsbDisk> _disks = [];
  UsbDisk? _selected;
  final _confirmCtrl = TextEditingController();
  final _labelCtrl = TextEditingController(text: 'A7USB');
  int _clusterKiB = 4;
  bool _quickFormat = true;
  String? _preHash;
  double? _hashProgress;
  bool _hashing = false;
  ImageHashAlgorithm _hashAlgo = ImageHashAlgorithm.sha256;
  final _expectedHashCtrl = TextEditingController();
  // 运行时 UEFI 媒体校验（DBX 撤销值 / Authenticode / SVN）。
  UefiValidationReport? _uefiReport;
  bool _uefiChecking = false;
  bool _uefiRiskAcknowledged = false;
  DateTime? _writeStart;
  FlashProgress? _progress;
  FlashResult? _result;
  FlashCancel? _cancelToken;
  bool _cancelling = false;
  String? _error;

  // 诊断能力（对标并超越 Rufus）：实时日志 + SMART 预检 + 设备报告。
  final FlashLog _flashLog = FlashLog();
  bool _logExpanded = false;
  final Map<String, SmartReport> _smartCache = {};
  final Set<String> _smartPending = {};
  final Map<String, ({int writeMBps, int readMBps})> _benchCache = {};
  final Set<String> _benchPending = {};
  final Map<String, ({bool ok, int badBytes, int deviceSize})> _capCache = {};
  final Set<String> _capPending = {};
  bool _exportingReport = false;

  // 写入前选项（对标 Rufus）。
  bool _wipe = false; // 全盘清零
  int _badblocks = 0; // 坏块检测轮数（0 = 关闭，1-4）
  bool _grubIsoFix = false; // 非混合 ISO 的 GRUB BIOS 修补
  bool _freedosMode = false; // 创建 FreeDOS 引导盘（无需镜像）
  bool _nonBootMode = false; // 非引导盘（纯格式化，无需镜像）
  NonBootPartitionScheme _nbScheme = NonBootPartitionScheme.mbr;
  DiskFileSystem _nbFs = DiskFileSystem.fat32;
  bool _useIsoMode = false; // Ubuntu 家族：ISO 模式（默认 dd）
  int _persistGiB = 4; // persistent 分区大小（1-16 GiB）
  PartitionScheme _isoScheme = PartitionScheme.mbr; // ISO 模式分区方案
  TargetSystem _isoTarget = TargetSystem.bios; // ISO 模式目标系统
  // 便携 Windows（Windows To Go / VHD）
  bool _wtgMode = false; // 装到分区
  bool _vhdMode = false; // 装到盘内 vhdx 文件
  bool _wtgAck = false; // 已准备 UEFI 真机验收
  bool _esdExportHint = false; // install.esd 超限，FAT32 走导出+拆分
  int _vhdGiB = 20;

  // Windows 体验定制（对标 Rufus 的 Windows User Experience 弹窗）
  bool _wueBypassReqs = false;
  bool _wueBypassAccount = false;
  bool _wueNoData = false;
  bool _wueLocalAccount = false;
  bool _wueRegional = false;
  bool _wueCa2023 = false;
  bool _wueAmiNtfs = true;
  bool _wueRemoveOneDrive = false;
  bool _wueRemoveOutlook = false;
  bool _wueRemoveTeams = false;
  bool _wueDisableCopilot = false;
  bool _wueDisableFastStartup = false;
  bool _wueDisableConsumerFeatures = false;
  bool _wueDisableStartAds = false;
  bool _wueDisableNewsFeeds = false;
  bool _wueHideEdgeFirstRun = false;
  bool _wueClassicContextMenu = false;
  bool _wueMoreStartPins = false;
  bool _wueCollapseSearch = false;
  bool _wueCopyLocale = false;
  String? _customUnattendPath;
  List<WimEdition> _wimEditions = const [];
  int _editionIndex = 1;
  final _wueUserCtrl =
      TextEditingController(text: Platform.environment['USER'] ?? '');

  @override
  void initState() {
    super.initState();
    final init = widget.initialImagePath;
    if (init != null && init.isNotEmpty && File(init).existsSync()) {
      _imagePath = init;
      _detect();
    }
  }

  @override
  void dispose() {
    if (_step == _Step.writing) _cancelToken?.cancel();
    _cancelToken?.dispose();
    _confirmCtrl.dispose();
    _labelCtrl.dispose();
    _expectedHashCtrl.dispose();
    _wueUserCtrl.dispose();
    super.dispose();
  }

  Future<void> _pickImage() async {
    final picked = await A7FilePickerDialog.show(
      context,
      title: '选择系统镜像（ISO）',
      extensions: const ['iso', 'img'],
    );
    if (!mounted) return;
    final path = picked.isEmpty ? '' : picked.first.path;
    if (path.isEmpty || !File(path).existsSync()) return;
    await _acceptImage(path);
  }

  Future<void> _acceptImage(String path) async {
    if (!mounted) return;
    setState(() {
      _imagePath = path;
      _mode = null;
      _error = null;
      _uefiReport = null;
      _uefiRiskAcknowledged = false;
      _freedosMode = false;
      _wtgAck = false;
      _grubIsoFix = false;
      _useIsoMode = false;
      _step = _Step.pickImage;
    });
    await _detect();
  }

  /// ISO 下载器：官方直连 → 校验 → 复用既有镜像识别链。
  Future<void> _downloadIso() async {
    final result = await showDialog<IsoDownloadResult>(
      context: context,
      builder: (_) => const IsoDownloadDialog(),
    );
    if (result == null || !result.ok || !mounted) return;
    await _acceptImage(result.path);
  }

  /// 进入 FreeDOS 模式（无需镜像）。
  void _enterFreeDosMode() {
    setState(() {
      _freedosMode = true;
      _imagePath = '';
      _mode = null;
      _target = null;
    });
  }

  Future<void> _detect() async {
    setState(() => _detecting = true);
    final result = widget.modeDetector != null
        ? await widget.modeDetector!(_imagePath)
        : await FlashModeDetector.detect(_imagePath);
    if (!mounted) return;
    setState(() {
      _detecting = false;
      _mode = result;
      // Windows 镜像按固件支持自动推荐分区方案/引导方式（Rufus 语义）；
      // dd 模式镜像自带分区表，不适用。
      _target = result.mode == FlashWriteMode.windowsIso
          ? FlashTargetPolicy.recommend(
              supportsUefi: result.supportsUefi,
              supportsBios: result.supportsBios,
            )
          : null;
      // ESD 超限时不再强制切 NTFS：FAT32 会先尝试导出为 WIM 再拆分。
      // 这里只设置提示位，真正的失败在写入阶段按 wimlib 返回码诚实报告。
      final wimName = (result.wimPath ?? '').toLowerCase();
      _esdExportHint = result.mode == FlashWriteMode.windowsIso &&
          result.needsSplit &&
          wimName.endsWith('.esd');
    });
  }

  Future<void> _loadDevices() async {
    final enumr = widget.deviceLoader != null
        ? await widget.deviceLoader!()
        : await UsbDeviceService.listAll();
    if (!mounted) return;
    setState(() => _disks = enumr.disks);
  }

  WindowsExperienceOptions get _wueOptions {
    final locale = WindowsExperienceOptions.detectWindowsLocale();
    return WindowsExperienceOptions(
      bypassRequirements: _wueBypassReqs,
      bypassOnlineAccount: _wueBypassAccount,
      disableDataCollection: _wueNoData,
      setLocalAccount: _wueLocalAccount,
      copyRegional: _wueRegional,
      copyLocale: _wueCopyLocale,
      inputLocale: locale.inputLocale,
      systemLocale: locale.systemLocale,
      userLocale: locale.userLocale,
      uiLanguage: locale.uiLanguage,
      uiLanguageFallback: locale.uiLanguageFallback,
      username: _wueUserCtrl.text,
      timeZone: WindowsExperienceOptions.detectWindowsTimeZone(),
      useCa2023Bootloaders: _wueCa2023,
      amiNtfsContinuousWrite: _wueAmiNtfs,
      removeOneDrive: _wueRemoveOneDrive,
      removeOutlook: _wueRemoveOutlook,
      removeTeams: _wueRemoveTeams,
      disableCopilot: _wueDisableCopilot,
      disableFastStartup: _wueDisableFastStartup,
      disableConsumerFeatures: _wueDisableConsumerFeatures,
      disableStartAds: _wueDisableStartAds,
      disableNewsFeeds: _wueDisableNewsFeeds,
      hideEdgeFirstRun: _wueHideEdgeFirstRun,
      restoreClassicContextMenu: _wueClassicContextMenu,
      moreStartPins: _wueMoreStartPins,
      collapseSearchBox: _wueCollapseSearch,
    );
  }

  FlashFormatOptions get _formatOptions => FlashFormatOptions(
        volumeLabel: _labelCtrl.text.trim(),
        clusterKiB: _clusterKiB,
        quickFormat: _quickFormat,
      );

  /// 写前计算镜像 SHA-256（对标 Rufus 的哈希检查按钮）。
  Future<void> _computeHash() async {
    if (_hashing || _imagePath.isEmpty) return;
    setState(() {
      _hashing = true;
      _preHash = null;
      _hashProgress = 0;
    });
    final hash = await UsbFlashService.computeImageHash(
      _imagePath,
      algorithm: _hashAlgo,
      onProgress: (p) {
        if (mounted) setState(() => _hashProgress = p);
      },
    );
    if (!mounted) return;
    setState(() {
      _hashing = false;
      if (hash.isNotEmpty) _preHash = hash;
    });
  }

  /// 运行时 UEFI 媒体校验：扫描 ISO 内的 EFI 文件并比对 DBX。
  Future<void> _runUefiValidation() async {
    if (_uefiChecking || _imagePath.isEmpty) return;
    setState(() {
      _uefiChecking = true;
      _uefiRiskAcknowledged = false;
    });
    try {
      final report = await UefiMediaValidator().validateIso(_imagePath);
      if (!mounted) return;
      setState(() => _uefiReport = report);
    } catch (e) {
      if (!mounted) return;
      setState(() => _uefiReport = UefiValidationReport(
            target: _imagePath,
            dbxSource: 'error',
            checkedAt: DateTime.now(),
            files: const [],
            errors: ['校验失败：$e'],
          ));
    } finally {
      if (mounted) setState(() => _uefiChecking = false);
    }
  }

  /// 风险是否存在——决定红色提示卡是否显示。勾选后仍需保持可见。
  bool get _hasUefiRisk => hasUefiRisk(_uefiReport);

  /// 是否因未确认风险而阻止写入。
  bool get _needsUefiAck =>
      needsUefiRiskAcknowledgement(_uefiReport, _uefiRiskAcknowledged);

  bool get _needsWtgAck => needsWtgAcceptance(_wtgMode || _vhdMode, _wtgAck);

  /// 用户点取消：立即给视觉反馈，再把 CANCEL 行发给 root helper。
  void _requestCancel() {
    if (_cancelling) return;
    setState(() => _cancelling = true);
    _cancelToken?.cancel();
  }

  void _closeWizard() {
    if (_step == _Step.writing) {
      _requestCancel();
      return;
    }
    Navigator.pop(context);
  }

  Future<void> _startWrite() async {
    final target = _selected;
    final mode = _mode;
    if (target == null ||
        !canStartFlashWrite(target, mode,
            nonBootMode: _nonBootMode, freedosMode: _freedosMode)) {
      return;
    }
    final preflightToken = FlashCancel();
    final injected = widget.engineConfig;
    final config = FlashEngineConfig(
      helperPath: injected?.helperPath,
      usePkexec: injected?.usePkexec ?? true,
      onLog: (source, line) => _flashLog.add(source, line),
      device: target,
      validateFinalMedia: injected?.validateFinalMedia ?? true,
      allowedMountPrefixes: injected?.allowedMountPrefixes ??
          const [
            '/mnt/a7usb.',
            '/media/a7usb.',
          ],
    );
    final imageBytes = _imagePath.isNotEmpty && File(_imagePath).existsSync()
        ? File(_imagePath).lengthSync()
        : 0;
    final persistBytes = _useIsoMode && mode?.liveFlavor != null
        ? _persistGiB * 1024 * 1024 * 1024
        : 0;
    final wimBytes = mode?.wimSizeBytes ?? 0;
    final expandedWindowsBytes = (wimBytes > 0 ? wimBytes : imageBytes) * 4;
    final requiredTarget = _nonBootMode || _freedosMode
        ? 8 * 1024 * 1024
        : _vhdMode
            ? _vhdGiB * 1024 * 1024 * 1024 + 64 * 1024 * 1024
            : _wtgMode
                ? expandedWindowsBytes + 64 * 1024 * 1024
                : mode?.mode == FlashWriteMode.ddImage && !_useIsoMode
                    ? imageBytes
                    : imageBytes + persistBytes + 64 * 1024 * 1024;
    final requiredTemp = mode != null && mode.mode == FlashWriteMode.windowsIso
        ? (mode.isEsd ? mode.wimSizeBytes * 4 : mode.wimSizeBytes) +
            64 * 1024 * 1024
        : 0;
    final preflight = await UsbFlashService.preflightWrite(
      device: target,
      config: config,
      imagePath: _imagePath.isEmpty ? null : _imagePath,
      requiredTargetBytes: requiredTarget,
      requiredTempBytes: requiredTemp,
      cancelToken: preflightToken,
    );
    preflightToken.complete();
    if (!mounted) return;
    if (!preflight.ok) {
      context.read<AppState>().showToast(preflight.message);
      return;
    }
    setState(() {
      _step = _Step.writing;
      _progress =
          const FlashProgress(FlashStage.partitioning, 0, detail: '预检通过，准备中…');
      _error = null;
      _cancelToken = FlashCancel();
      _cancelling = false;
    });
    final token = _cancelToken!;
    _writeStart = DateTime.now();
    _flashLog.clear();
    _flashLog.info('开始写入 ${DateTime.now().toIso8601String()}');
    void onProgress(FlashProgress p) {
      if (!mounted || token.isCancelled) return;
      if (p.detail.isNotEmpty && p.detail != _progress?.detail) {
        _flashLog.add('stage', '${p.stage.name}: ${p.detail}');
      }
      setState(() => _progress = p);
    }

    final FlashResult result;
    if (_nonBootMode) {
      result = await UsbFlashService.writeNonBootDisk(
        device: target,
        fs: _nbFs,
        scheme: _nbScheme,
        format: _formatOptions,
        onProgress: onProgress,
        config: config,
        cancelToken: token,
      );
    } else if (_freedosMode) {
      result = await UsbFlashService.writeFreeDos(
        device: target,
        onProgress: onProgress,
        config: config,
        cancelToken: token,
      );
    } else if (mode?.mode == FlashWriteMode.windowsIso &&
        (_wtgMode || _vhdMode)) {
      final sevenZip = BundledToolResolver.executeAny(
          BundledToolResolver.archiveBackendCandidates);
      final wimlib = BundledToolResolver.execute('wimlib-imagex');
      if (sevenZip == null || wimlib == null) {
        result = const FlashResult(
            ok: false, message: '缺少内部组件（7zz / wimlib），请重新安装应用');
      } else if (_wtgMode) {
        result = await UsbFlashService.writeWindowsToGo(
          device: target,
          isoPath: _imagePath,
          sevenZipPath: sevenZip,
          wimlibPath: wimlib,
          onProgress: onProgress,
          config: config,
          cancelToken: token,
          editionIndex: _editionIndex,
        );
      } else {
        result = await UsbFlashService.writeWindowsVhd(
          device: target,
          isoPath: _imagePath,
          sevenZipPath: sevenZip,
          wimlibPath: wimlib,
          vhdMiB: _vhdGiB * 1024,
          editionIndex: _editionIndex,
          onProgress: onProgress,
          config: config,
          cancelToken: token,
        );
      }
    } else if (mode?.mode == FlashWriteMode.windowsIso) {
      final sevenZip = BundledToolResolver.executeAny(
          BundledToolResolver.archiveBackendCandidates);
      final wimlib = BundledToolResolver.execute('wimlib-imagex');
      if (sevenZip == null || wimlib == null) {
        result = const FlashResult(
            ok: false, message: '缺少内部组件（7zz / wimlib），请重新安装应用');
      } else {
        result = await UsbFlashService.writeWindowsImage(
          device: target,
          isoPath: _imagePath,
          mode: mode!,
          sevenZipPath: sevenZip,
          wimlibPath: wimlib,
          onProgress: onProgress,
          config: config,
          cancelToken: token,
          target: _target ??
              const FlashTargetChoice(PartitionScheme.mbr, TargetSystem.uefi),
          format: _formatOptions,
          wue: _wueOptions,
          customUnattendPath: _customUnattendPath,
        );
      }
    } else if (_useIsoMode &&
        (mode?.liveFlavor != null || (mode?.isoModeAvailable ?? false))) {
      final sevenZip = BundledToolResolver.executeAny(
          BundledToolResolver.archiveBackendCandidates);
      if (sevenZip == null) {
        result = const FlashResult(ok: false, message: '缺少内部组件（7zz），请重新安装应用');
      } else {
        result = await UsbFlashService.writeUbuntuIso(
          device: target,
          isoPath: _imagePath,
          sevenZipPath: sevenZip,
          // 手动 ISO 模式不建持久化分区（helper 侧同样校验）。
          persistentMiB: mode?.liveFlavor == null ? 0 : _persistGiB * 1024,
          format: _formatOptions,
          scheme: _isoScheme,
          target: _isoTarget,
          flavor: mode?.liveFlavor,
          onProgress: onProgress,
          config: config,
          cancelToken: token,
        );
      }
    } else {
      result = await UsbFlashService.writeDdImage(
        device: target,
        isoPath: _imagePath,
        onProgress: onProgress,
        config: config,
        cancelToken: token,
        wipe: _wipe,
        badblocksPasses: _badblocks,
        grubIsoFix: _grubIsoFix,
      );
    }
    token.complete();
    if (!mounted) return;
    _flashLog.add(
      'result',
      '${result.ok ? '成功' : result.cancelled ? '已取消' : '失败'}: ${result.message}',
    );
    setState(() {
      _result = result;
      _step = _Step.result;
      _cancelling = false;
    });
  }

  // ── 骨架：左步骤栏 + 右内容区（与批量解压向导统一） ────────────────────

  static const _sideSteps = ['选择镜像', '选择设备', '确认写入', '正在写入', '完成'];

  int get _sideIndex => switch (_step) {
        _Step.pickImage => 0,
        _Step.pickDevice => 1,
        _Step.confirm => 2,
        _Step.writing => 3,
        _Step.result => 4,
      };

  String get _stepTitle => switch (_step) {
        _Step.pickImage => '选择镜像',
        _Step.pickDevice => '选择设备',
        _Step.confirm => '确认写入',
        _Step.writing => '正在写入',
        _Step.result => '完成',
      };

  String get _stepSubtitle => switch (_step) {
        _Step.pickImage => '添加需要写入的系统镜像',
        _Step.pickDevice => '选择目标 USB 设备，写入将销毁其全部数据',
        _Step.confirm => '输入设备节点末段，确认了解销毁性操作',
        _Step.writing => '请保持设备连接，不要中途拔出',
        _Step.result => '制作结果',
      };

  /// 当前步骤是否允许回退（写入中/结果页不可回退）。
  /// 无镜像的纯格式化/FreeDOS 模式在选镜像步也需要「上一步」退回正常流程，
  /// 否则误入后无法返回选择镜像。
  bool get _canGoBack =>
      _step == _Step.pickDevice ||
      _step == _Step.confirm ||
      (_step == _Step.pickImage && (_nonBootMode || _freedosMode));

  @override
  Widget build(BuildContext context) {
    final a7 = context.a7;
    return Dialog(
      backgroundColor: Colors.transparent,
      child: Container(
        width: 780,
        height: 560,
        decoration: BoxDecoration(
          color: a7.panel,
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: a7.line),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _sideBar(a7),
            VerticalDivider(width: 1, color: a7.line),
            Expanded(
              child: _mainArea(a7),
            ),
          ],
        ),
      ),
    );
  }

  /// 左侧栏：工具标识 + 垂直步骤列表（当前步骤高亮）。
  Widget _sideBar(A7Theme a7) {
    return Container(
      width: 232,
      padding: const EdgeInsets.fromLTRB(18, 20, 14, 20),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                width: 34,
                height: 34,
                decoration: BoxDecoration(
                  color: a7.cyanSoft,
                  borderRadius: BorderRadius.circular(9),
                  border: Border.all(color: a7.cyan.withValues(alpha: 0.35)),
                ),
                child: Icon(Icons.system_update_alt, size: 18, color: a7.cyan),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('制作启动盘',
                        style: TextStyle(
                            fontSize: 13.5,
                            fontWeight: FontWeight.w800,
                            color: a7.t1)),
                    Text('USB / Linux · Windows',
                        style: TextStyle(fontSize: 10.5, color: a7.t3)),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 24),
          for (var i = 0; i < _sideSteps.length; i++) _sideStepItem(a7, i),
          const Spacer(),
          Text('写入经系统授权执行\n数据销毁不可恢复',
              style: TextStyle(fontSize: 10.5, color: a7.t4, height: 1.5)),
        ],
      ),
    );
  }

  Widget _sideStepItem(A7Theme a7, int i) {
    final idx = _sideIndex;
    final isDone = i < idx || (i == 4 && _step == _Step.result);
    final active = i == idx;
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
        decoration: BoxDecoration(
          color: active ? a7.brand.withValues(alpha: 0.10) : Colors.transparent,
          borderRadius: BorderRadius.circular(8),
        ),
        child: Row(
          children: [
            Container(
              width: 20,
              height: 20,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: isDone ? a7.brand : Colors.transparent,
                border: Border.all(
                    color: active ? a7.brand : a7.line,
                    width: active ? 1.6 : 1.2),
              ),
              alignment: Alignment.center,
              child: isDone && !active
                  ? Icon(Icons.check, size: 12, color: a7.brand)
                  : Text('${i + 1}',
                      style: TextStyle(
                          fontSize: 10,
                          fontWeight: FontWeight.w700,
                          color: active ? a7.brand : a7.t4)),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Text(_sideSteps[i],
                  style: TextStyle(
                      fontSize: 12.5,
                      fontWeight: active ? FontWeight.w700 : FontWeight.w500,
                      color: active ? a7.t1 : a7.t3)),
            ),
          ],
        ),
      ),
    );
  }

  /// 右侧：标题区 + 滚动内容 + 底部全宽按钮。
  Widget _mainArea(A7Theme a7) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        // 标题行：步骤标题 + 关闭。
        Padding(
          padding: const EdgeInsets.fromLTRB(24, 20, 16, 0),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(_stepTitle,
                        style: TextStyle(
                            fontSize: 17,
                            fontWeight: FontWeight.w800,
                            color: a7.t1)),
                    const SizedBox(height: 4),
                    Text(_stepSubtitle,
                        style: TextStyle(fontSize: 12, color: a7.t3)),
                  ],
                ),
              ),
              IconButton(
                tooltip: _step == _Step.writing ? '取消写入' : '关闭',
                onPressed: _closeWizard,
                icon: Icon(Icons.close, size: 18, color: a7.t3),
              ),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(24, 6, 24, 0),
          child: Divider(height: 1, color: a7.line),
        ),
        // 内容区。
        Expanded(
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(24, 16, 24, 16),
            child: SizedBox(
              width: double.infinity,
              child: switch (_step) {
                _Step.pickImage => _buildPickImage(a7),
                _Step.pickDevice => _buildPickDevice(a7),
                _Step.confirm => _buildConfirm(a7),
                _Step.writing => _buildWriting(a7),
                _Step.result => _buildResult(a7),
              },
            ),
          ),
        ),
        // 底部全宽按钮行（参照批量解压向导）。
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 4, 20, 18),
          child: _footerButtons(a7),
        ),
      ],
    );
  }

  Widget _footerButtons(A7Theme a7) {
    final children = <Widget>[];
    // 上一步（次级，仅可回退步骤显示）。
    if (_canGoBack) {
      children.add(SizedBox(
        width: 110,
        child: OutlinedButton(
          onPressed: () => setState(() {
            if (_step == _Step.pickImage) {
              // 无镜像的纯格式化/FreeDOS 模式：直接退回正常选镜像流程。
              _nonBootMode = false;
              _freedosMode = false;
            } else {
              _step =
                  _step == _Step.confirm ? _Step.pickDevice : _Step.pickImage;
            }
          }),
          child: Text('上一步', style: TextStyle(fontSize: 13, color: a7.t2)),
        ),
      ));
      children.add(const SizedBox(width: 12));
    }
    // 主按钮：全宽。
    switch (_step) {
      case _Step.pickImage:
        // 非引导盘 / FreeDOS 不需要镜像，底部主按钮同样可进入下一步。
        if (_nonBootMode ||
            _freedosMode ||
            (_mode != null && _mode!.writable)) {
          children.add(Expanded(
            child: FilledButton(
              onPressed: () async {
                await _loadDevices();
                if (mounted) setState(() => _step = _Step.pickDevice);
              },
              child: const Text('下一步', style: TextStyle(fontSize: 13.5)),
            ),
          ));
        } else {
          children.add(Expanded(
            child: OutlinedButton(
              onPressed: null,
              child: Text(_detecting ? '识别镜像中…' : '请先选择镜像',
                  style: TextStyle(fontSize: 13.5, color: a7.t4)),
            ),
          ));
        }
      case _Step.pickDevice:
        children.add(Expanded(
          child: FilledButton(
            onPressed: _selected == null
                ? null
                : () {
                    _confirmCtrl.clear();
                    setState(() => _step = _Step.confirm);
                  },
            child: const Text('下一步', style: TextStyle(fontSize: 13.5)),
          ),
        ));
      case _Step.confirm:
        final expectSeg = _selected!.device.split('/').last;
        final inputOk = _confirmCtrl.text.trim() == expectSeg;
        children.add(Expanded(
          child: FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: inputOk ? a7.red : a7.red.withValues(alpha: 0.3),
            ),
            onPressed:
                inputOk && !_needsUefiAck && !_needsWtgAck ? _startWrite : null,
            child: Text(
                !inputOk
                    ? '输入「$expectSeg」后可写入'
                    : _needsUefiAck
                        ? '请先确认 UEFI 风险'
                        : _needsWtgAck
                            ? '请先确认真机验收准备'
                            : '确认写入',
                style: const TextStyle(fontSize: 13.5)),
          ),
        ));
      case _Step.writing:
        children.add(Expanded(
          child: OutlinedButton(
            // 立即给出视觉反馈；helper 在 root 侧终止 dd 可能需要几秒
            // （尤其设备 I/O 慢时），按钮不能不回应。
            onPressed: _cancelling ? null : _requestCancel,
            child: Text(_cancelling ? '正在取消…（最多等待数秒）' : '取消写入',
                style: TextStyle(fontSize: 13.5, color: a7.red)),
          ),
        ));
      case _Step.result:
        children.add(Expanded(
          child: FilledButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('完成', style: TextStyle(fontSize: 13.5)),
          ),
        ));
    }
    return Row(children: children);
  }

  // ── 共用小组件 ────────────────────────────────────────────────────────

  Widget _panel(
    A7Theme a7, {
    required Widget child,
    Color? border,
    Color? bg,
    EdgeInsets padding = const EdgeInsets.all(12),
  }) {
    return Container(
      width: double.infinity,
      padding: padding,
      decoration: BoxDecoration(
        color: bg ?? a7.panel2,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: border ?? a7.line),
      ),
      child: child,
    );
  }

  Widget _kv(
    A7Theme a7,
    String label,
    String value, {
    bool mono = false,
    Color? valueColor,
  }) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 76,
            child: Text(label, style: TextStyle(fontSize: 11.5, color: a7.t3)),
          ),
          Expanded(
            child: SelectableText(value,
                style: TextStyle(
                    fontSize: 12,
                    color: valueColor ?? a7.t1,
                    fontFamily: mono ? 'monospace' : null,
                    fontWeight: mono ? null : FontWeight.w600)),
          ),
        ],
      ),
    );
  }

  // ── 步骤 1：选择镜像 ──────────────────────────────────────────────────
  Widget _buildPickImage(A7Theme a7) {
    // 非引导盘模式：无镜像，展示说明。
    if (_nonBootMode) {
      return _nonBootPanel(a7);
    }

    // FreeDOS 模式：无镜像，展示说明。
    if (_freedosMode) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _panel(
            a7,
            bg: a7.brand.withValues(alpha: 0.06),
            border: a7.brand.withValues(alpha: 0.35),
            child: Row(
              children: [
                Icon(Icons.terminal, size: 20, color: a7.brand),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text('FreeDOS 引导盘（无需镜像）',
                          style: TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w700,
                              color: a7.t1)),
                      const SizedBox(height: 2),
                      Text('FreeDOS 1.4 内核 · FAT32 · BIOS/Legacy 引导',
                          style: TextStyle(fontSize: 10.5, color: a7.t3)),
                    ],
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 12),
          _panel(
            a7,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                for (final r in [
                  '创建最小可引导的 FreeDOS 环境（KERNEL.SYS + COMMAND.COM）',
                  '用于刷新主板 BIOS / 运行 DOS 级工具（对标 Rufus 的 FreeDOS）',
                  'FreeDOS 引导扇区按实际文件系统几何修补（ms-sys 记录）',
                  'BIOS/Legacy 引导；UEFI 机器需在固件菜单选择 Legacy 项',
                ])
                  Padding(
                    padding: const EdgeInsets.only(bottom: 3),
                    child: Text('·  $r',
                        style: TextStyle(fontSize: 11.5, color: a7.t2)),
                  ),
              ],
            ),
          ),
        ],
      );
    }

    // 空态：虚线拖放风格（与批量解压的「点击或拖拽」区一致）。
    if (_imagePath.isEmpty) {
      return Column(
        children: [
          InkWell(
            borderRadius: BorderRadius.circular(10),
            onTap: _pickImage,
            child: Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(vertical: 34),
              decoration: BoxDecoration(
                color: a7.panel2,
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: a7.line, width: 1.2),
              ),
              child: Column(
                children: [
                  Icon(Icons.upload_file, size: 28, color: a7.brand),
                  const SizedBox(height: 10),
                  Text('点击选择镜像文件',
                      style: TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w600,
                          color: a7.t1)),
                  const SizedBox(height: 4),
                  Text('支持 Linux 发行版与 Windows 安装镜像（ISO / IMG）',
                      style: TextStyle(fontSize: 11.5, color: a7.t3)),
                ],
              ),
            ),
          ),
          if (_error != null) ...[
            const SizedBox(height: 12),
            Text(_error!, style: TextStyle(fontSize: 12, color: a7.red)),
          ],
          const SizedBox(height: 14),
          // 官方源下载 / FreeDOS / 非引导盘入口。
          Align(
            alignment: Alignment.centerLeft,
            child: Wrap(
              spacing: 12,
              children: [
                TextButton.icon(
                  onPressed: _downloadIso,
                  icon: Icon(Icons.download, size: 15, color: a7.brand),
                  label: Text('或从官方源下载 ISO',
                      style: TextStyle(fontSize: 12, color: a7.brand)),
                ),
                TextButton.icon(
                  onPressed: _enterFreeDosMode,
                  icon: Icon(Icons.terminal, size: 15, color: a7.t3),
                  label: Text('或创建 FreeDOS 引导盘（无需镜像）',
                      style: TextStyle(fontSize: 12, color: a7.t2)),
                ),
                TextButton.icon(
                  onPressed: () => setState(() => _nonBootMode = true),
                  icon: Icon(Icons.storage, size: 15, color: a7.t3),
                  label: Text('或创建非引导盘（纯格式化）',
                      style: TextStyle(fontSize: 12, color: a7.t2)),
                ),
              ],
            ),
          ),
        ],
      );
    }

    final fileName = _imagePath.split('/').last;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        // 镜像信息卡。
        _panel(
          a7,
          bg: a7.brand.withValues(alpha: 0.06),
          border: a7.brand.withValues(alpha: 0.35),
          child: Row(
            children: [
              Icon(Icons.disc_full, size: 20, color: a7.brand),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(fileName,
                        style: TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w700,
                            color: a7.t1)),
                    const SizedBox(height: 2),
                    Text(_imagePath,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                            fontSize: 10.5,
                            color: a7.t3,
                            fontFamily: 'monospace')),
                  ],
                ),
              ),
              Wrap(
                spacing: 4,
                children: [
                  TextButton(
                    onPressed: _downloadIso,
                    child: Text('重新下载',
                        style: TextStyle(fontSize: 12, color: a7.brand)),
                  ),
                  TextButton(
                    onPressed: _pickImage,
                    child: Text('更换',
                        style: TextStyle(fontSize: 12, color: a7.brand)),
                  ),
                ],
              ),
            ],
          ),
        ),
        const SizedBox(height: 14),
        if (_detecting)
          Row(children: [
            SizedBox(
              width: 14,
              height: 14,
              child: CircularProgressIndicator(strokeWidth: 2, color: a7.brand),
            ),
            const SizedBox(width: 10),
            Text('正在识别镜像类型…', style: TextStyle(fontSize: 12.5, color: a7.t2)),
          ])
        else if (_mode != null) ...[
          _modeCard(a7),
          const SizedBox(height: 12),
          _hashPanel(a7),
          const SizedBox(height: 12),
          _uefiSecurityPanel(a7),
          if (_mode!.liveFlavor != null || _mode!.isoModeAvailable) ...[
            const SizedBox(height: 12),
            _ubuntuModePanel(a7),
          ],
          if (_mode!.mode == FlashWriteMode.windowsIso && _target != null) ...[
            const SizedBox(height: 12),
            _targetSelector(a7),
            const SizedBox(height: 12),
            _wtgPanel(a7),
            _wuePanel(a7),
          ],
          if (_mode!.mode == FlashWriteMode.ddImage &&
              _mode!.bootable &&
              !_mode!.hybrid) ...[
            const SizedBox(height: 12),
            _nonHybridPanel(a7),
          ],
          if (_mode!.unsupportedReason.isNotEmpty) ...[
            const SizedBox(height: 12),
            _panel(
              a7,
              bg: a7.redSoft,
              border: a7.red.withValues(alpha: 0.4),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Icon(Icons.block, size: 16, color: a7.red),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(_mode!.unsupportedReason,
                        style: TextStyle(fontSize: 12, color: a7.red)),
                  ),
                ],
              ),
            ),
          ],
          // 其他创建方式入口：选了镜像后也要能切到非引导盘/FreeDOS，
          // 否则 FAT16/exFAT/ext2-4 等文件系统选项无法被发现。
          const SizedBox(height: 10),
          Align(
            alignment: Alignment.centerLeft,
            child: Wrap(
              spacing: 12,
              children: [
                TextButton.icon(
                  onPressed: _enterFreeDosMode,
                  icon: Icon(Icons.terminal, size: 15, color: a7.t3),
                  label: Text('或创建 FreeDOS 引导盘（无需镜像）',
                      style: TextStyle(fontSize: 12, color: a7.t2)),
                ),
                TextButton.icon(
                  onPressed: () => setState(() => _nonBootMode = true),
                  icon: Icon(Icons.storage, size: 15, color: a7.t3),
                  label: Text('或创建非引导盘（纯格式化）',
                      style: TextStyle(fontSize: 12, color: a7.t2)),
                ),
              ],
            ),
          ),
        ],
      ],
    );
  }

  Widget _modeCard(A7Theme a7) {
    final isWin = _mode!.mode == FlashWriteMode.windowsIso;
    final target = _target;
    return _panel(
      a7,
      bg: a7.cyanSoft,
      border: a7.cyan.withValues(alpha: 0.35),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(isWin ? Icons.desktop_windows : Icons.terminal,
                  size: 15, color: a7.cyan),
              const SizedBox(width: 7),
              Expanded(
                child: Text(
                  isWin
                      ? 'Windows 镜像 · ${target?.toString() ?? '准备中'}'
                      : '原始镜像 · 逐字节写入（dd 模式）',
                  style: TextStyle(
                      fontSize: 13, fontWeight: FontWeight.w700, color: a7.t1),
                ),
              ),
            ],
          ),
          const SizedBox(height: 7),
          for (final r in _mode!.reasons)
            Padding(
              padding: const EdgeInsets.only(bottom: 3),
              child:
                  Text('·  $r', style: TextStyle(fontSize: 11.5, color: a7.t2)),
            ),
        ],
      ),
    );
  }

  // ── 分区方案 × 目标系统（Rufus 矩阵）──────────────────────────────────

  Widget _targetSelector(A7Theme a7) {
    final choice = _target!;
    final m = _mode!;
    // BIOS 需要随包 GRUB 引导资产；缺失则诚实禁用。
    final biosReady = UsbFlashService.resolveGrubAssets() != null;
    final biosEnabled = m.supportsBios && biosReady;
    final uefiEnabled = m.supportsUefi;
    // NTFS 路线（UEFI:NTFS）需要随包签名引导镜像。
    final uefiNtfsReady = UsbFlashService.resolveUefiNtfsAsset() != null;
    final gptEnabled = m.supportsUefi; // GPT 只服务 UEFI。

    return _panel(
      a7,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('分区方案与引导方式（老机器 BIOS 请选「BIOS（Legacy）」）',
              style: TextStyle(
                  fontSize: 11.5, fontWeight: FontWeight.w700, color: a7.t3)),
          const SizedBox(height: 10),
          Row(
            children: [
              SizedBox(
                  width: 76,
                  child: Text('分区方案',
                      style: TextStyle(fontSize: 11.5, color: a7.t3))),
              _segChip(a7, PartitionScheme.mbr.label,
                  selected: choice.scheme == PartitionScheme.mbr,
                  enabled: true,
                  onTap: () => _pickTarget(scheme: PartitionScheme.mbr)),
              const SizedBox(width: 8),
              _segChip(a7, PartitionScheme.gpt.label,
                  selected: choice.scheme == PartitionScheme.gpt,
                  enabled: gptEnabled,
                  onTap: () => _pickTarget(scheme: PartitionScheme.gpt)),
              if (!gptEnabled) ...[
                const SizedBox(width: 6),
                Text('镜像无 UEFI 引导文件',
                    style: TextStyle(fontSize: 10.5, color: a7.t4)),
              ],
            ],
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              SizedBox(
                  width: 76,
                  child: Text('目标系统',
                      style: TextStyle(fontSize: 11.5, color: a7.t3))),
              _segChip(a7, '仅 BIOS',
                  selected:
                      choice.target == TargetSystem.bios && !choice.dualBoot,
                  enabled: biosEnabled,
                  onTap: () => _pickTarget(
                      scheme: PartitionScheme.mbr,
                      target: TargetSystem.bios,
                      dualBoot: false)),
              const SizedBox(width: 6),
              _segChip(a7, 'BIOS 或 UEFI',
                  selected:
                      choice.target == TargetSystem.bios && choice.dualBoot,
                  enabled: biosEnabled && uefiEnabled,
                  onTap: () => _pickTarget(
                      scheme: PartitionScheme.mbr,
                      target: TargetSystem.bios,
                      dualBoot: true)),
              const SizedBox(width: 6),
              _segChip(a7, 'UEFI',
                  selected: choice.target == TargetSystem.uefi,
                  enabled: uefiEnabled,
                  onTap: () =>
                      _pickTarget(target: TargetSystem.uefi, dualBoot: false)),
              if (m.supportsBios && !biosReady) ...[
                const SizedBox(width: 6),
                Text('缺少 BIOS 引导组件，请重装应用',
                    style: TextStyle(fontSize: 10.5, color: a7.amber)),
              ],
            ],
          ),
          if (choice.target == TargetSystem.uefi) ...[
            const SizedBox(height: 8),
            Row(
              children: [
                SizedBox(
                    width: 76,
                    child: Text('文件系统',
                        style: TextStyle(fontSize: 11.5, color: a7.t3))),
                _segChip(a7, 'FAT32（自动拆分）',
                    selected: !choice.ntfsUefi,
                    enabled: true,
                    onTap: () => _pickTarget(ntfsUefi: false)),
                const SizedBox(width: 8),
                _segChip(a7, 'NTFS（UEFI:NTFS）',
                    selected: choice.ntfsUefi,
                    enabled: uefiNtfsReady,
                    onTap: () => _pickTarget(ntfsUefi: true)),
                if (!uefiNtfsReady) ...[
                  const SizedBox(width: 6),
                  Text('缺少 uefi-ntfs.img，请重装应用',
                      style: TextStyle(fontSize: 10.5, color: a7.amber)),
                ],
              ],
            ),
          ] else
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text('BIOS 目标固定使用 NTFS（盘尾附 UEFI:NTFS 引导分区）',
                  style: TextStyle(fontSize: 10.5, color: a7.t4)),
            ),
          if (_esdExportHint) ...[
            const SizedBox(height: 6),
            Text(
              'install.esd 超过 4 GiB：FAT32 模式会先导出为 WIM 再拆分。'
              '仅未加密 ESD 有效；加密 ESD 会失败并提示改用 NTFS。',
              style: TextStyle(fontSize: 10.5, color: a7.amber, height: 1.4),
            ),
          ],
          // 与 Rufus 的差异说明：Rufus 用一个下拉列出全部 FS 并按引导
          // 类型置灰；我们的引导链只认 FAT32/NTFS，其余 FS 放在非引导盘
          // 模式，这里明确列出并给出跳转，避免用户以为功能缺失。
          const SizedBox(height: 6),
          Wrap(
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: 6,
            children: [
              Text('引导盘仅支持 FAT32 / NTFS；FAT16、exFAT、ext2/3/4 用于非引导盘',
                  style: TextStyle(fontSize: 10.5, color: a7.t4)),
              TextButton(
                onPressed: () => setState(() => _nonBootMode = true),
                child: Text('切换到非引导盘',
                    style: TextStyle(fontSize: 10.5, color: a7.brand)),
              ),
            ],
          ),
          const SizedBox(height: 10),
          for (final r in FlashTargetPolicy.describe(choice))
            Padding(
              padding: const EdgeInsets.only(bottom: 3),
              child:
                  Text('·  $r', style: TextStyle(fontSize: 11, color: a7.t2)),
            ),
          const SizedBox(height: 10),
          _formatOptionsPanel(a7),
        ],
      ),
    );
  }

  // ── Windows 体验定制（对标 Rufus 的 Windows User Experience）──────────
  /// 便携 Windows：Windows To Go（装到分区）/ VHD（装到盘内 vhdx 文件）。
  Widget _wtgPanel(A7Theme a7) {
    final hivexReady = UsbFlashService.resolveHivexSh() != null;
    final enabled = hivexReady && !_wtgMode && !_vhdMode;
    return _panel(
      a7,
      bg: (_wtgMode || _vhdMode) ? a7.brand.withValues(alpha: 0.07) : null,
      border: (_wtgMode || _vhdMode) ? a7.brand.withValues(alpha: 0.4) : null,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.directions_walk, size: 15, color: a7.brand),
              const SizedBox(width: 7),
              Expanded(
                child: Text('便携 Windows（Windows To Go / VHD）',
                    style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w700,
                        color: a7.t1)),
              ),
            ],
          ),
          const SizedBox(height: 4),
          Text(
            '把完整 Windows 装进 U 盘当便携系统。耗时 30-60 分钟，'
            '强烈建议 USB 3.0 以上接口；USB 2.0 基本不可用。',
            style: TextStyle(fontSize: 10.5, color: a7.t3, height: 1.45),
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              _segChip(a7, '普通安装盘（默认）',
                  selected: !_wtgMode && !_vhdMode,
                  enabled: true,
                  onTap: () => setState(() {
                        _wtgMode = false;
                        _vhdMode = false;
                        _wtgAck = false;
                      })),
              _segChip(a7, 'Windows To Go（分区）',
                  selected: _wtgMode,
                  enabled: enabled || _wtgMode,
                  onTap: () => setState(() {
                        _wtgMode = true;
                        _vhdMode = false;
                        _wtgAck = false;
                      })),
              _segChip(a7, 'VHD（盘内虚拟磁盘）',
                  selected: _vhdMode,
                  enabled: enabled || _vhdMode,
                  onTap: () => setState(() {
                        _wtgMode = false;
                        _vhdMode = true;
                        _wtgAck = false;
                      })),
            ],
          ),
          if (_vhdMode) ...[
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Text('虚拟磁盘大小', style: TextStyle(fontSize: 11.5, color: a7.t3)),
                for (final g in const [20, 30, 40, 60])
                  _segChip(a7, '$g GiB',
                      selected: _vhdGiB == g,
                      enabled: true,
                      onTap: () => setState(() => _vhdGiB = g)),
              ],
            ),
          ],
          if ((_wtgMode || _vhdMode)) ...[
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Text('Windows 版本',
                    style: TextStyle(fontSize: 11.5, color: a7.t3)),
                DropdownButton<int>(
                  value: _editionIndex,
                  isDense: true,
                  items: [
                    if (_wimEditions.isEmpty)
                      const DropdownMenuItem<int>(
                          value: 1, child: Text('默认（第 1 个版本）')),
                    for (final e in _wimEditions)
                      DropdownMenuItem<int>(
                          value: e.index, child: Text(e.label)),
                  ],
                  onChanged: (v) =>
                      setState(() => _editionIndex = v ?? _editionIndex),
                ),
                TextButton(
                  onPressed: () async {
                    final picked = await openFile(
                      acceptedTypeGroups: const [
                        XTypeGroup(
                            label: 'WIM/ESD', extensions: ['wim', 'esd']),
                      ],
                    );
                    if (!mounted || picked == null) return;
                    final wimlib = BundledToolResolver.execute('wimlib-imagex');
                    if (wimlib == null) return;
                    final editions = await UsbFlashService.detectWimEditions(
                      wimPath: picked.path,
                      wimlibPath: wimlib,
                    );
                    if (!mounted) return;
                    setState(() {
                      _wimEditions = editions;
                      if (editions.isNotEmpty &&
                          !editions.any((e) => e.index == _editionIndex)) {
                        _editionIndex = editions.first.index;
                      }
                    });
                  },
                  child: Text('从本地 WIM 读取版本…',
                      style: TextStyle(fontSize: 11, color: a7.brand)),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Container(
              padding: const EdgeInsets.all(8),
              decoration: BoxDecoration(
                color: a7.amber.withValues(alpha: 0.08),
                borderRadius: BorderRadius.circular(5),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '注意：BIOS 引导不支持（仅 UEFI）；BCD 构造依赖 hivex，'
                    '尚未经真机验证，首次使用请准备一台可引导 UEFI 机器试启动。'
                    '制作会清空整盘；若无法引导，请用设置中的诊断导出报告定位 BCD 字段。',
                    style: TextStyle(
                        fontSize: 10.5, color: a7.amber, height: 1.45),
                  ),
                  Row(
                    children: [
                      Checkbox(
                        value: _wtgAck,
                        activeColor: a7.amber,
                        visualDensity: VisualDensity.compact,
                        onChanged: (v) => setState(() => _wtgAck = v ?? false),
                      ),
                      Text('我已准备 UEFI 真机验收，接受引导未验证风险',
                          style: TextStyle(fontSize: 11, color: a7.t1)),
                    ],
                  ),
                ],
              ),
            ),
          ],
          if (!hivexReady) ...[
            const SizedBox(height: 6),
            Text('缺少 hivexsh 组件，便携 Windows 不可用（请重装应用）',
                style: TextStyle(fontSize: 10.5, color: a7.red)),
          ],
        ],
      ),
    );
  }

  Widget _wuePanel(A7Theme a7) {
    return _panel(
      a7,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.tune, size: 14, color: a7.t3),
              const SizedBox(width: 6),
              Text('Windows 体验定制（可选）',
                  style: TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w700,
                      color: a7.t3)),
            ],
          ),
          const SizedBox(height: 8),
          _wueToggle(a7, '移除 4GB+ 内存 / Secure Boot / TPM 2.0 要求',
              _wueBypassReqs, (v) => _wueBypassReqs = v),
          const SizedBox(height: 6),
          _wueToggle(a7, '移除在线 Microsoft 账户要求', _wueBypassAccount,
              (v) => _wueBypassAccount = v),
          const SizedBox(height: 6),
          _wueToggle(a7, '禁用数据收集（跳过隐私提问）', _wueNoData, (v) => _wueNoData = v),
          const SizedBox(height: 6),
          _wueToggle(a7, '使用当前用户名创建本地管理员账户', _wueLocalAccount,
              (v) => _wueLocalAccount = v),
          if (_wueLocalAccount) ...[
            const SizedBox(height: 6),
            Padding(
              padding: const EdgeInsets.only(left: 24),
              child: SizedBox(
                height: 30,
                child: TextField(
                  controller: _wueUserCtrl,
                  onChanged: (_) => setState(() {}),
                  style: TextStyle(fontSize: 12, color: a7.t1),
                  decoration: InputDecoration(
                    isDense: true,
                    contentPadding:
                        const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
                    hintText: '账户名（空密码，首次登录修改）',
                    border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(7)),
                  ),
                ),
              ),
            ),
          ],
          const SizedBox(height: 6),
          _wueToggle(
              a7,
              '使用当前时区（${WindowsExperienceOptions.detectWindowsTimeZone()}）',
              _wueRegional,
              (v) => _wueRegional = v),
          const SizedBox(height: 6),
          _wueToggle(
              a7,
              '复制区域 / 键盘 / OOBE 语言（推测：'
              '${WindowsExperienceOptions.detectWindowsLocale().uiLanguage} / '
              '${WindowsExperienceOptions.detectWindowsLocale().inputLocale}）',
              _wueCopyLocale,
              (v) => _wueCopyLocale = v),
          const SizedBox(height: 6),
          _wueToggle(a7, '使用 Windows CA 2023 签名引导器（需 25H2+）', _wueCa2023,
              (v) => _wueCa2023 = v),
          const SizedBox(height: 6),
          _wueToggle(a7, 'NTFS 连续写入（规避 AMI UEFI 驱动缺陷）', _wueAmiNtfs,
              (v) => _wueAmiNtfs = v),
          const SizedBox(height: 6),
          Row(
            children: [
              TextButton(
                onPressed: () async {
                  final picked = await openFile(
                    acceptedTypeGroups: const [
                      XTypeGroup(label: 'XML', extensions: ['xml']),
                    ],
                  );
                  if (!mounted || picked == null) return;
                  setState(() => _customUnattendPath = picked.path);
                },
                child: Text('导入自定义 unattend.xml…',
                    style: TextStyle(fontSize: 11, color: a7.brand)),
              ),
              if (_customUnattendPath != null) ...[
                Expanded(
                  child: Text(_customUnattendPath!,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 10.5, color: a7.t3)),
                ),
                IconButton(
                  visualDensity: VisualDensity.compact,
                  icon: const Icon(Icons.close, size: 14),
                  tooltip: '清除自定义文件',
                  onPressed: () => setState(() => _customUnattendPath = null),
                ),
              ],
            ],
          ),
          const SizedBox(height: 6),
          ExpansionTile(
            tilePadding: EdgeInsets.zero,
            childrenPadding: const EdgeInsets.only(left: 8),
            title: Text('Rufus QoL 选项（12 项）',
                style: TextStyle(fontSize: 11.5, color: a7.t2)),
            children: [
              _wueToggle(a7, '移除 OneDrive', _wueRemoveOneDrive,
                  (v) => _wueRemoveOneDrive = v),
              const SizedBox(height: 6),
              _wueToggle(a7, '移除 Outlook', _wueRemoveOutlook,
                  (v) => _wueRemoveOutlook = v),
              const SizedBox(height: 6),
              _wueToggle(
                  a7, '移除 Teams', _wueRemoveTeams, (v) => _wueRemoveTeams = v),
              const SizedBox(height: 6),
              _wueToggle(a7, '禁用 Copilot', _wueDisableCopilot,
                  (v) => _wueDisableCopilot = v),
              const SizedBox(height: 6),
              _wueToggle(a7, '禁用快速启动', _wueDisableFastStartup,
                  (v) => _wueDisableFastStartup = v),
              const SizedBox(height: 6),
              _wueToggle(a7, '禁用消费者功能与设备元数据联网', _wueDisableConsumerFeatures,
                  (v) => _wueDisableConsumerFeatures = v),
              const SizedBox(height: 6),
              _wueToggle(a7, '关闭开始菜单广告与 Bing 推荐', _wueDisableStartAds,
                  (v) => _wueDisableStartAds = v),
              const SizedBox(height: 6),
              _wueToggle(a7, '关闭资讯与广告流', _wueDisableNewsFeeds,
                  (v) => _wueDisableNewsFeeds = v),
              const SizedBox(height: 6),
              _wueToggle(a7, '跳过 Edge 首次运行体验', _wueHideEdgeFirstRun,
                  (v) => _wueHideEdgeFirstRun = v),
              const SizedBox(height: 6),
              _wueToggle(a7, '恢复经典右键菜单', _wueClassicContextMenu,
                  (v) => _wueClassicContextMenu = v),
              const SizedBox(height: 6),
              _wueToggle(a7, '更多开始菜单固定项与快捷位置', _wueMoreStartPins,
                  (v) => _wueMoreStartPins = v),
              const SizedBox(height: 6),
              _wueToggle(a7, '搜索框折叠为图标', _wueCollapseSearch,
                  (v) => _wueCollapseSearch = v),
            ],
          ),
          if (_wueOptions.hasAny) ...[
            const SizedBox(height: 8),
            Text(
                '写入时生成 unattend.xml 并注入 boot.wim，'
                '由 Windows 安装器自动应用（不修改 install.wim）。',
                style: TextStyle(fontSize: 10.5, color: a7.t4)),
          ],
        ],
      ),
    );
  }

  Widget _wueToggle(
      A7Theme a7, String label, bool value, void Function(bool) onChanged) {
    return InkWell(
      borderRadius: BorderRadius.circular(7),
      onTap: () => setState(() => onChanged(!value)),
      child: Row(
        children: [
          Container(
            width: 16,
            height: 16,
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(4),
              border: Border.all(color: value ? a7.brand : a7.line, width: 1.4),
              color: value ? a7.brand : Colors.transparent,
            ),
            child: value ? Icon(Icons.check, size: 11, color: a7.panel) : null,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(label,
                style: TextStyle(fontSize: 11.5, color: value ? a7.t1 : a7.t2)),
          ),
        ],
      ),
    );
  }

  /// 格式化选项（对标 Rufus 的 Volume label / Cluster size / Quick format）。
  Widget _formatOptionsPanel(A7Theme a7) {
    final err = _formatOptions.validationError;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Divider(height: 1, color: a7.line),
        const SizedBox(height: 8),
        Row(
          children: [
            SizedBox(
                width: 76,
                child:
                    Text('卷标', style: TextStyle(fontSize: 11.5, color: a7.t3))),
            SizedBox(
              width: 130,
              height: 30,
              child: TextField(
                controller: _labelCtrl,
                maxLength: 11,
                onChanged: (_) => setState(() {}),
                style: TextStyle(
                    fontSize: 12, color: a7.t1, fontFamily: 'monospace'),
                decoration: InputDecoration(
                  isDense: true,
                  counterText: '',
                  contentPadding:
                      const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
                  border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(7)),
                ),
              ),
            ),
            if (err != null) ...[
              const SizedBox(width: 8),
              Text(err, style: TextStyle(fontSize: 10.5, color: a7.red)),
            ],
          ],
        ),
        const SizedBox(height: 8),
        Row(
          children: [
            SizedBox(
                width: 76,
                child: Text('簇大小',
                    style: TextStyle(fontSize: 11.5, color: a7.t3))),
            for (final k in [4, 8, 16, 32, 64]) ...[
              const SizedBox(width: 5),
              _segChip(a7, '${k}K',
                  selected: _clusterKiB == k,
                  enabled: true,
                  onTap: () => setState(() => _clusterKiB = k)),
            ],
          ],
        ),
        const SizedBox(height: 8),
        Row(
          children: [
            _optionToggle(a7, '快速格式化（推荐）',
                selected: _quickFormat,
                enabled: true,
                onTap: () => setState(() => _quickFormat = !_quickFormat)),
            const SizedBox(width: 8),
            if (!_quickFormat)
              Text('关闭 = 先清零分区，耗时显著增加',
                  style: TextStyle(fontSize: 10.5, color: a7.amber)),
          ],
        ),
      ],
    );
  }

  void _pickTarget({
    PartitionScheme? scheme,
    TargetSystem? target,
    bool? ntfsUefi,
    bool? dualBoot,
  }) {
    final cur = _target!;
    var next = FlashTargetChoice(
      scheme ?? cur.scheme,
      target ?? cur.target,
      ntfsUefi: ntfsUefi ?? cur.ntfsUefi,
      dualBoot: dualBoot ?? cur.dualBoot,
    );
    // GPT 只服务 UEFI；BIOS 只能用 MBR —— 互斥调整（Rufus 同款联动）。
    if (next.scheme == PartitionScheme.gpt &&
        next.target == TargetSystem.bios) {
      next = target != null
          ? FlashTargetChoice(PartitionScheme.mbr, TargetSystem.bios,
              dualBoot: dualBoot ?? cur.dualBoot)
          : const FlashTargetChoice(PartitionScheme.gpt, TargetSystem.uefi);
    }
    if (next == cur) return;
    setState(() => _target = next);
  }

  Widget _segChip(
    A7Theme a7,
    String label, {
    required bool selected,
    required bool enabled,
    required VoidCallback onTap,
  }) {
    final color = selected ? a7.brand : a7.t2;
    return InkWell(
      borderRadius: BorderRadius.circular(7),
      onTap: enabled ? onTap : null,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
        decoration: BoxDecoration(
          color: selected
              ? a7.brand.withValues(alpha: 0.14)
              : (enabled ? Colors.transparent : a7.line.withValues(alpha: 0.2)),
          borderRadius: BorderRadius.circular(7),
          border: Border.all(
              color: selected ? a7.brand : a7.line, width: selected ? 1.4 : 1),
        ),
        child: Text(label,
            style: TextStyle(
                fontSize: 12,
                fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                color: enabled ? color : a7.t4)),
      ),
    );
  }

  // ── ISO 模式选择（对标 Rufus：持久化容量 / 未知 ISO 手选 ISO 模式）────
  Widget _ubuntuModePanel(A7Theme a7) {
    final flavor = _mode?.liveFlavor;
    // 手动 ISO 模式：镜像带 GRUB 配置但不是 Ubuntu/Debian 衍生，
    // 解包后不建持久化分区、不注入内核参数。
    final manual = flavor == null;
    return _panel(
      a7,
      bg: a7.brand.withValues(alpha: 0.05),
      border: a7.brand.withValues(alpha: 0.3),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(manual ? '镜像 · 写入模式（手动 ISO 模式可用）' : '${flavor.label} 镜像 · 写入模式',
              style: TextStyle(
                  fontSize: 12, fontWeight: FontWeight.w700, color: a7.t1)),
          const SizedBox(height: 8),
          Row(
            children: [
              _segChip(a7, 'DD 原始写入',
                  selected: !_useIsoMode,
                  enabled: true,
                  onTap: () => setState(() => _useIsoMode = false)),
              const SizedBox(width: 8),
              _segChip(a7, manual ? 'ISO 模式（解包，无持久化）' : 'ISO 模式（持久化）',
                  selected: _useIsoMode,
                  enabled: true,
                  onTap: () => setState(() => _useIsoMode = true)),
            ],
          ),
          if (_useIsoMode) ...[
            const SizedBox(height: 10),
            Row(
              children: [
                SizedBox(
                    width: 76,
                    child: Text('分区方案',
                        style: TextStyle(fontSize: 11.5, color: a7.t3))),
                _segChip(a7, 'MBR',
                    selected: _isoScheme == PartitionScheme.mbr,
                    enabled: true,
                    onTap: () =>
                        setState(() => _isoScheme = PartitionScheme.mbr)),
                const SizedBox(width: 6),
                _segChip(a7, 'GPT',
                    selected: _isoScheme == PartitionScheme.gpt,
                    enabled: true,
                    onTap: () => setState(() {
                          _isoScheme = PartitionScheme.gpt;
                          _isoTarget = TargetSystem.uefi; // Rufus：GPT 只有 UEFI
                        })),
                const SizedBox(width: 6),
                Text('GPT 仅 UEFI（Rufus 规则）',
                    style: TextStyle(fontSize: 10.5, color: a7.t4)),
              ],
            ),
            const SizedBox(height: 8),
            Row(
              children: [
                SizedBox(
                    width: 76,
                    child: Text('目标系统',
                        style: TextStyle(fontSize: 11.5, color: a7.t3))),
                _segChip(a7, 'BIOS 或 UEFI',
                    selected: _isoTarget == TargetSystem.bios &&
                        _isoScheme == PartitionScheme.mbr,
                    enabled: _isoScheme == PartitionScheme.mbr,
                    onTap: () => setState(() {
                          _isoScheme = PartitionScheme.mbr;
                          _isoTarget = TargetSystem.bios;
                        })),
                const SizedBox(width: 6),
                _segChip(a7, 'UEFI',
                    selected: _isoTarget == TargetSystem.uefi,
                    enabled: true,
                    onTap: () =>
                        setState(() => _isoTarget = TargetSystem.uefi)),
              ],
            ),
            if (!manual) ...[
              const SizedBox(height: 10),
              Row(
                children: [
                  SizedBox(
                      width: 76,
                      child: Text('持久化容量',
                          style: TextStyle(fontSize: 11.5, color: a7.t3))),
                  for (final g in [1, 2, 4, 8, 16]) ...[
                    const SizedBox(width: 5),
                    _segChip(a7, '${g}G',
                        selected: _persistGiB == g,
                        enabled: true,
                        onTap: () => setState(() => _persistGiB = g)),
                  ],
                ],
              ),
              const SizedBox(height: 8),
              Text(
                  '解包 ISO 到 FAT32 主分区，另建 ext4 '
                  '${flavor.volumeLabel} 分区；'
                  'Live 环境中的改动（文件/设置）重启后保留。',
                  style: TextStyle(fontSize: 10.5, color: a7.t2)),
            ] else ...[
              const SizedBox(height: 10),
              Container(
                padding: const EdgeInsets.all(9),
                decoration: BoxDecoration(
                  color: a7.amber.withValues(alpha: 0.12),
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(color: a7.amber.withValues(alpha: 0.45)),
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Icon(Icons.warning_amber_rounded,
                        size: 15, color: a7.amber),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        '解包到单个 FAT32 分区，只用内嵌 GRUB 重建 BIOS 引导链；'
                        '不注入内核参数、不改卷标、不建持久化分区。\n'
                        '该镜像不是 Ubuntu/Debian 衍生，启动大概率失败 —— '
                        '仅供实验，失败请切回 DD 模式（DD 对这种镜像本来就有效）。',
                        style: TextStyle(
                            fontSize: 10.5, color: a7.t2, height: 1.45),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 6),
              Text('GRUB 配置：${_mode?.isoGrubConfig ?? '未识别'}',
                  style: TextStyle(fontSize: 10.5, color: a7.t4)),
            ],
          ] else
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(
                  'DD 模式逐字节写入镜像自带分区表，无持久化；'
                  '需要保存改动请切换 ISO 模式。',
                  style: TextStyle(fontSize: 10.5, color: a7.t3)),
            ),
        ],
      ),
    );
  }

  // ── 写前镜像校验值（对标 Rufus 的哈希检查）─────────────────────────────
  Widget _uefiSecurityPanel(A7Theme a7) {
    final report = _uefiReport;
    final color = report == null
        ? a7.t3
        : report.isClean
            ? a7.green
            : a7.red;
    return _panel(
      a7,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.verified_user, size: 14, color: a7.t3),
              const SizedBox(width: 6),
              Text('UEFI / Secure Boot 安全校验',
                  style: TextStyle(
                      fontSize: 12, fontWeight: FontWeight.w700, color: a7.t1)),
              const Spacer(),
              TextButton(
                onPressed: _uefiChecking ? null : _runUefiValidation,
                child: Text(
                  _uefiChecking ? '校验中…' : '扫描镜像',
                  style: TextStyle(fontSize: 12, color: a7.brand),
                ),
              ),
            ],
          ),
          const SizedBox(height: 4),
          Text(
            report == null
                ? uefiSecurityExplanation
                : report.isClean
                    ? '已扫描 ${report.files.length} 个 EFI 文件：未发现撤销项（来源：${report.dbxSource}）。'
                    : '发现 ${report.revokedCount} 个风险项（来源：${report.dbxSource}）。',
            style: TextStyle(fontSize: 11.5, color: color),
          ),
          if (report != null) ...[
            const SizedBox(height: 6),
            for (final reason in report.allReasons.take(4))
              Padding(
                padding: const EdgeInsets.only(bottom: 2),
                child: Text('· $reason',
                    style: TextStyle(fontSize: 10.5, color: a7.red)),
              ),
            for (final error in report.errors.take(3))
              Padding(
                padding: const EdgeInsets.only(bottom: 2),
                child: Text('· $error',
                    style: TextStyle(fontSize: 10.5, color: a7.t3)),
              ),
            if (report.allReasons.length > 4)
              Text('另有 ${report.allReasons.length - 4} 项，详见日志。',
                  style: TextStyle(fontSize: 10.5, color: a7.t3)),
          ],
        ],
      ),
    );
  }

  Widget _uefiRiskPanel(A7Theme a7) {
    if (!_hasUefiRisk) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: _panel(
        a7,
        bg: a7.redSoft,
        border: a7.red.withValues(alpha: 0.4),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(Icons.warning_amber, size: 16, color: a7.red),
            const SizedBox(width: 8),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('该镜像包含被 UEFI 撤销列表标记的引导文件',
                      style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w700,
                          color: a7.red)),
                  const SizedBox(height: 4),
                  Text('在启用 Secure Boot 的机器上可能无法引导。继续写入前请确认你了解风险。',
                      style: TextStyle(fontSize: 11, color: a7.t2)),
                  const SizedBox(height: 6),
                  Row(
                    children: [
                      Checkbox(
                        value: _uefiRiskAcknowledged,
                        onChanged: (v) =>
                            setState(() => _uefiRiskAcknowledged = v ?? false),
                        activeColor: a7.red,
                        visualDensity: VisualDensity.compact,
                      ),
                      Text('我已了解风险，仍要写入',
                          style: TextStyle(fontSize: 11.5, color: a7.t1)),
                    ],
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _hashPanel(A7Theme a7) {
    return _panel(
      a7,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.fingerprint, size: 14, color: a7.t3),
              const SizedBox(width: 6),
              Text('镜像校验值',
                  style: TextStyle(
                      fontSize: 12, fontWeight: FontWeight.w700, color: a7.t1)),
              const Spacer(),
              TextButton(
                onPressed: _hashing ? null : _computeHash,
                child: Text(_hashing ? '计算中…' : '计算 ${_hashAlgo.label}',
                    style: TextStyle(fontSize: 11.5, color: a7.brand)),
              ),
            ],
          ),
          const SizedBox(height: 4),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              for (final a in ImageHashAlgorithm.values)
                _segChip(a7, a.label,
                    selected: _hashAlgo == a,
                    enabled: !_hashing,
                    onTap: () => setState(() {
                          _hashAlgo = a;
                          _preHash = null;
                        })),
            ],
          ),
          if (_hashing) ...[
            const SizedBox(height: 4),
            LinearProgressIndicator(
              value: _hashProgress ?? 0,
              color: a7.brand,
              backgroundColor: a7.line,
              minHeight: 4,
            ),
          ],
          if (_preHash != null) ...[
            const SizedBox(height: 6),
            SelectableText(_preHash!,
                style: TextStyle(
                    fontSize: 10.5, color: a7.green, fontFamily: 'monospace')),
            const SizedBox(height: 6),
            TextField(
              controller: _expectedHashCtrl,
              style: TextStyle(
                  fontSize: 10.5, fontFamily: 'monospace', color: a7.t1),
              decoration: InputDecoration(
                isDense: true,
                hintText: '粘贴官网公布的 ${_hashAlgo.label} 自动比对（可选）',
                hintStyle: TextStyle(fontSize: 10.5, color: a7.t4),
                contentPadding:
                    const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(5),
                  borderSide: BorderSide(color: a7.line),
                ),
              ),
              onChanged: (_) => setState(() {}),
            ),
            if (_preHash != null)
              Builder(builder: (context) {
                final ok = UsbFlashService.matchHash(
                    _preHash!, _expectedHashCtrl.text);
                if (ok == null) return const SizedBox.shrink();
                return Padding(
                  padding: const EdgeInsets.only(top: 5),
                  child: Row(
                    children: [
                      Icon(ok ? Icons.verified : Icons.error_outline,
                          size: 14, color: ok ? a7.green : a7.red),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          ok ? '与官方公布值一致，镜像完整' : '与官方公布值不一致 —— 镜像可能损坏或被篡改，请勿使用',
                          style: TextStyle(
                              fontSize: 11, color: ok ? a7.green : a7.red),
                        ),
                      ),
                    ],
                  ),
                );
              }),
          ],
        ],
      ),
    );
  }

  // ── 非混合 ISO：警告 + 可选 GRUB BIOS 修补 ────────────────────────────
  Widget _nonHybridPanel(A7Theme a7) {
    final fixAvailable = UsbFlashService.resolveGrubIsoAssets() != null;
    return _panel(
      a7,
      bg: a7.amberSoft,
      border: a7.amber.withValues(alpha: 0.4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(Icons.warning_amber_rounded, size: 15, color: a7.amber),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                    '该镜像为非混合 ISO（无 MBR 分区表），'
                    'dd 写入后 BIOS 大概率无法引导；UEFI 可能可用。',
                    style: TextStyle(fontSize: 11.5, color: a7.amber)),
              ),
            ],
          ),
          if (fixAvailable) ...[
            const SizedBox(height: 8),
            InkWell(
              borderRadius: BorderRadius.circular(7),
              onTap: () => setState(() => _grubIsoFix = !_grubIsoFix),
              child: Row(
                children: [
                  Container(
                    width: 16,
                    height: 16,
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(4),
                      border: Border.all(
                          color: _grubIsoFix ? a7.brand : a7.line, width: 1.4),
                      color: _grubIsoFix ? a7.brand : Colors.transparent,
                    ),
                    child: _grubIsoFix
                        ? Icon(Icons.check, size: 11, color: a7.panel)
                        : null,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      '写入前修补：覆盖 GRUB（iso9660）BIOS 引导代码'
                      '（要求镜像内含 /boot/grub/grub.cfg，多数现代发行版满足）',
                      style: TextStyle(fontSize: 11, color: a7.t2),
                    ),
                  ),
                ],
              ),
            ),
          ] else ...[
            const SizedBox(height: 8),
            Text(
                '未找到 GRUB 修补组件（重装应用可修复）；'
                '建议改用该发行版的 hybrid 镜像。',
                style: TextStyle(fontSize: 10.5, color: a7.t3)),
          ],
        ],
      ),
    );
  }

  Widget _nonBootPanel(A7Theme a7) {
    return _panel(
      a7,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.storage, size: 18, color: a7.brand),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('非引导盘（仅格式化）',
                        style: TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w700,
                            color: a7.t1)),
                    const SizedBox(height: 2),
                    Text('对标 Rufus 的 Non bootable：只分区+格式化，不写任何引导代码',
                        style: TextStyle(fontSize: 10.5, color: a7.t3)),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          Wrap(
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: 5,
            runSpacing: 6,
            children: [
              SizedBox(
                  width: 76,
                  child: Text('分区方案',
                      style: TextStyle(fontSize: 11.5, color: a7.t3))),
              for (final sc in NonBootPartitionScheme.values)
                _segChip(a7, sc.label,
                    selected: _nbScheme == sc,
                    enabled: true,
                    onTap: () => setState(() => _nbScheme = sc)),
            ],
          ),
          const SizedBox(height: 8),
          // 七种文件系统在窄窗口下会溢出面板 —— Wrap 自动换行。
          Wrap(
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: 4,
            runSpacing: 6,
            children: [
              SizedBox(
                  width: 76,
                  child: Text('文件系统',
                      style: TextStyle(fontSize: 11.5, color: a7.t3))),
              for (final f in DiskFileSystem.values)
                _segChip(a7, f.label,
                    selected: _nbFs == f,
                    enabled: true,
                    onTap: () => setState(() => _nbFs = f)),
            ],
          ),
          const SizedBox(height: 10),
          _formatOptionsPanel(a7),
        ],
      ),
    );
  }

  // ── 步骤 2：选择设备 ──────────────────────────────────────────────────
  Widget _buildPickDevice(A7Theme a7) {
    final targets = _disks.where((d) => d.safeTarget).toList();
    final unsafe = _disks.where((d) => !d.safeTarget).toList();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('检测到的可写入设备',
            style: TextStyle(
                fontSize: 11.5, fontWeight: FontWeight.w700, color: a7.t3)),
        const SizedBox(height: 8),
        if (targets.isEmpty)
          _panel(
            a7,
            child: Row(
              children: [
                Icon(Icons.usb_off, size: 18, color: a7.amber),
                const SizedBox(width: 10),
                Expanded(
                  child: Text('未检测到可写入的 USB 设备\n请插入 U 盘后点击下方「刷新设备列表」',
                      style: TextStyle(
                          fontSize: 12.5, color: a7.amber, height: 1.5)),
                ),
              ],
            ),
          )
        else
          for (final d in targets) ...[
            Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: _deviceCard(a7, d),
            ),
            Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: _smartCard(a7, d),
            ),
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: _deviceToolsCard(a7, d),
            ),
          ],
        if (unsafe.isNotEmpty) ...[
          const SizedBox(height: 2),
          Text(
            '不可作为目标：${unsafe.map((d) => '${d.displayName}（${d.wedged ? '无响应，I/O 挂起，请拔出重插' : d.systemDisk ? '系统盘' : '固定硬盘'}）').join('、')}',
            style: TextStyle(fontSize: 11, color: a7.t4),
          ),
        ],
        if (_selected != null) ...[
          const SizedBox(height: 4),
          Align(
            alignment: Alignment.centerLeft,
            child: TextButton.icon(
              onPressed: _exportingReport
                  ? null
                  : () => _exportDeviceReport(_selected!),
              icon: Icon(Icons.description_outlined, size: 14, color: a7.t3),
              label: Text(_exportingReport ? '正在生成报告…' : '导出设备诊断报告',
                  style: TextStyle(fontSize: 11.5, color: a7.t2)),
            ),
          ),
        ],
        const SizedBox(height: 10),
        Align(
          alignment: Alignment.centerLeft,
          child: TextButton.icon(
            onPressed: _loadDevices,
            icon: Icon(Icons.refresh, size: 14, color: a7.brand),
            label:
                Text('刷新设备列表', style: TextStyle(fontSize: 12, color: a7.brand)),
          ),
        ),
        const SizedBox(height: 8),
        // 选项前移：在选盘阶段就能看到并可修改（确认页仍可再改）。
        if (!_freedosMode) _preWriteOptions(a7),
      ],
    );
  }

  /// SMART 预检卡片（异步加载，缓存结果）。
  Widget _smartCard(A7Theme a7, UsbDisk d) {
    final report = _smartCache[d.device];
    final loading = _smartPending.contains(d.device);
    return _panel(
      a7,
      bg: report?.hasWarning == true ? a7.amber.withValues(alpha: 0.08) : null,
      border:
          report?.hasWarning == true ? a7.amber.withValues(alpha: 0.4) : null,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(
            report?.hasWarning == true
                ? Icons.warning_amber
                : Icons.health_and_safety,
            size: 15,
            color: report?.hasWarning == true
                ? a7.amber
                : (report?.healthy == true ? a7.green : a7.t3),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  loading
                      ? 'SMART 检测中…'
                      : (report?.summary ?? '点击检测设备 SMART 健康状态'),
                  style: TextStyle(
                      fontSize: 11.5,
                      color: report?.hasWarning == true ? a7.amber : a7.t2),
                ),
                if (report != null &&
                    report.available &&
                    report.supported &&
                    !loading)
                  Padding(
                    padding: const EdgeInsets.only(top: 3),
                    child: Text(
                      '通电 ${report.powerOnHours ?? '?'} h · 重映射 ${report.reallocatedSectors ?? '?'} · ${report.temperatureC ?? '?'}°C',
                      style: TextStyle(fontSize: 10.5, color: a7.t4),
                    ),
                  ),
              ],
            ),
          ),
          TextButton(
            onPressed: loading ? null : () => _runSmartCheck(d),
            child: Text(report == null ? '检测' : '重测',
                style: TextStyle(fontSize: 11.5, color: a7.brand)),
          ),
        ],
      ),
    );
  }

  Future<void> _runSmartCheck(UsbDisk d) async {
    if (_smartPending.contains(d.device)) return;
    setState(() => _smartPending.add(d.device));
    final report = await SmartChecker.check(d.device);
    if (!mounted) return;
    setState(() {
      _smartPending.remove(d.device);
      _smartCache[d.device] = report;
    });
  }

  /// 导出当前选中设备的诊断报告（文本，供 issue 使用）。
  Future<void> _exportDeviceReport(UsbDisk d) async {
    if (_exportingReport) return;
    setState(() => _exportingReport = true);
    try {
      final text = await DeviceReport.build(
        d,
        smart: _smartCache[d.device],
        flashLog: _flashLog.toText(),
      );
      final ts = DateTime.now()
          .toIso8601String()
          .replaceAll(':', '-')
          .split('.')
          .first;
      final path = '${Directory.systemTemp.path}/a7-diag-$ts.txt';
      await File(path).writeAsString(text);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('诊断报告已导出：$path')),
      );
    } finally {
      if (mounted) setState(() => _exportingReport = false);
    }
  }

  /// 设备读写测速（需要该盘已挂载——测试文件写在挂载点上）。
  Future<void> _runBenchmark(UsbDisk d) async {
    if (_benchPending.contains(d.device)) return;
    if (d.mountedPoints.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('该设备未挂载，无法测速。请先在文件管理器中挂载它。')),
      );
      return;
    }
    setState(() => _benchPending.add(d.device));
    final r = await UsbFlashService.benchmarkDevice(
      mountPath: d.mountedPoints.first,
      onProgress: (_) {},
    );
    if (!mounted) return;
    setState(() {
      _benchPending.remove(d.device);
      if (r != null) _benchCache[d.device] = r;
    });
    if (r == null && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('测速失败（挂载点不可写或空间不足）')),
      );
    }
  }

  /// 真实容量验证（扩容盘检测）。破坏性：会清空整盘。
  Future<void> _runCapacityCheck(UsbDisk d) async {
    if (_capPending.contains(d.device)) return;
    final confirm = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('验证真实容量'),
        content: Text(
          '将向 ${d.displayName} 写入测试模式并读回校验。\n\n'
          '这会销毁该盘全部数据，耗时与容量成正比（32 GB 约 10-30 分钟）。\n\n'
          '用途：识别「标称 128 GB 实际只有 8 GB」的扩容盘——这类盘写满即损坏数据。',
          style: const TextStyle(fontSize: 13, height: 1.5),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('取消')),
          FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('开始验证')),
        ],
      ),
    );
    if (confirm != true || !mounted) return;
    setState(() => _capPending.add(d.device));
    final r = await UsbFlashService.verifyCapacity(
      device: d,
      onProgress: (_) {},
    );
    if (!mounted) return;
    setState(() {
      _capPending.remove(d.device);
      if (r != null) _capCache[d.device] = r;
    });
    if (r == null && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('容量验证失败或已取消')),
      );
    }
  }

  /// 设备工具卡：测速 + 容量验证。
  Widget _deviceToolsCard(A7Theme a7, UsbDisk d) {
    final bench = _benchCache[d.device];
    final cap = _capCache[d.device];
    final benchBusy = _benchPending.contains(d.device);
    final capBusy = _capPending.contains(d.device);
    return _panel(
      a7,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.speed, size: 15, color: a7.t3),
              const SizedBox(width: 7),
              Expanded(
                child: Text(
                  benchBusy
                      ? '测速中…'
                      : bench == null
                          ? '未测速（可判断这块盘够不够快做启动盘）'
                          : '写入 ${bench.writeMBps} MB/s · 读取 ${bench.readMBps} MB/s',
                  style: TextStyle(fontSize: 11.5, color: a7.t2),
                ),
              ),
              TextButton(
                onPressed: benchBusy ? null : () => _runBenchmark(d),
                child: Text(bench == null ? '测速' : '重测',
                    style: TextStyle(fontSize: 11.5, color: a7.brand)),
              ),
            ],
          ),
          if (bench != null)
            Padding(
              padding: const EdgeInsets.only(left: 22, bottom: 2),
              child: Text(
                bench.writeMBps < 10
                    ? '偏慢：USB2 口或低端盘，做启动盘会很慢'
                    : bench.writeMBps < 30
                        ? '一般：写入启动盘需数分钟到十几分钟'
                        : '良好：适合做启动盘',
                style: TextStyle(
                    fontSize: 10.5,
                    color: bench.writeMBps < 10 ? a7.amber : a7.t4),
              ),
            ),
          const SizedBox(height: 2),
          Row(
            children: [
              Icon(Icons.sd_storage, size: 15, color: a7.t3),
              const SizedBox(width: 7),
              Expanded(
                child: Text(
                  capBusy
                      ? '容量验证中…'
                      : cap == null
                          ? '未验证真实容量（识别扩容盘/假容量）'
                          : cap.ok
                              ? '容量属实：全盘写入读回一致'
                              : '异常：${cap.badBytes} 字节无法写入或读回 —— 疑似扩容盘或坏块',
                  style: TextStyle(
                      fontSize: 11.5,
                      color:
                          cap == null ? a7.t2 : (cap.ok ? a7.green : a7.red)),
                ),
              ),
              TextButton(
                onPressed: capBusy ? null : () => _runCapacityCheck(d),
                child: Text(cap == null ? '验证' : '再验',
                    style: TextStyle(fontSize: 11.5, color: a7.brand)),
              ),
            ],
          ),
        ],
      ),
    );
  }

  /// 实时日志窗口（Rufus 的 log dialog，增强为可折叠面板 + 导出）。
  Widget _logPanel(A7Theme a7) {
    return _panel(
      a7,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.article_outlined, size: 15, color: a7.t3),
              const SizedBox(width: 7),
              Expanded(
                child: Text('实时日志（${_flashLog.entries.length} 条）',
                    style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w700,
                        color: a7.t1)),
              ),
              TextButton(
                onPressed: () => setState(() => _logExpanded = !_logExpanded),
                child: Text(_logExpanded ? '收起' : '展开',
                    style: TextStyle(fontSize: 11.5, color: a7.brand)),
              ),
              TextButton(
                onPressed: () async {
                  final path = '${Directory.systemTemp.path}/a7-flash-log.txt';
                  await _flashLog.saveTo(path);
                  if (!mounted) return;
                  ScaffoldMessenger.of(context)
                      .showSnackBar(SnackBar(content: Text('日志已导出：$path')));
                },
                child: Text('导出',
                    style: TextStyle(fontSize: 11.5, color: a7.brand)),
              ),
            ],
          ),
          if (_logExpanded)
            Container(
              height: 150,
              padding: const EdgeInsets.all(8),
              decoration: BoxDecoration(
                color: a7.bg.withValues(alpha: 0.6),
                borderRadius: BorderRadius.circular(5),
              ),
              child: ListView.builder(
                itemCount: _flashLog.entries.length,
                itemBuilder: (context, i) {
                  final e = _flashLog.entries[i];
                  return Padding(
                    padding: const EdgeInsets.only(bottom: 2),
                    child: Text(
                      e.format(),
                      style: TextStyle(
                          fontSize: 10,
                          fontFamily: 'monospace',
                          color: e.source == 'stderr' ? a7.amber : a7.t3),
                    ),
                  );
                },
              ),
            ),
        ],
      ),
    );
  }

  Widget _deviceCard(A7Theme a7, UsbDisk d) {
    final selected = _selected?.device == d.device;
    return InkWell(
      borderRadius: BorderRadius.circular(10),
      onTap: () => setState(() => _selected = d),
      child: Container(
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: selected ? a7.brand.withValues(alpha: 0.08) : a7.panel2,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(
              color: selected ? a7.brand : a7.line, width: selected ? 1.6 : 1),
        ),
        child: Row(
          children: [
            Icon(Icons.usb, size: 20, color: selected ? a7.brand : a7.t3),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('${d.displayName}  ·  ${d.sizeLabel}',
                      style: TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w700,
                          color: a7.t1)),
                  const SizedBox(height: 3),
                  Text(
                    '${d.device}    SN ${d.serial ?? '未知'}'
                    '${d.mounted ? '    （将自动卸载）' : ''}'
                    '${d.is4Kn ? '    4Kn · 4096B 扇区' : ''}',
                    style: TextStyle(
                        fontSize: 11,
                        color: d.is4Kn ? a7.amber : a7.t3,
                        fontFamily: 'monospace'),
                  ),
                ],
              ),
            ),
            Container(
              width: 18,
              height: 18,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                border: Border.all(
                    color: selected ? a7.brand : a7.line, width: 1.6),
                color: selected ? a7.brand : Colors.transparent,
              ),
              child: selected
                  ? Icon(Icons.check, size: 12, color: a7.panel)
                  : null,
            ),
          ],
        ),
      ),
    );
  }

  // ── 步骤 3：确认写入 ──────────────────────────────────────────────────
  Widget _buildConfirm(A7Theme a7) {
    final d = _selected!;
    final expectSeg = d.device.split('/').last;
    final inputOk = _confirmCtrl.text.trim() == expectSeg;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _uefiRiskPanel(a7),
        _panel(
          a7,
          bg: a7.redSoft,
          border: a7.red.withValues(alpha: 0.45),
          padding: const EdgeInsets.all(14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Icon(Icons.warning_amber_rounded, size: 17, color: a7.red),
                  const SizedBox(width: 7),
                  Text('销毁性操作',
                      style: TextStyle(
                          fontSize: 13.5,
                          fontWeight: FontWeight.w800,
                          color: a7.red)),
                ],
              ),
              const SizedBox(height: 10),
              _kv(a7, '目标设备', d.displayName),
              _kv(a7, '容量', d.sizeLabel),
              _kv(a7, '设备节点', d.device, mono: true),
              if (d.serial != null) _kv(a7, '序列号', d.serial!, mono: true),
              const SizedBox(height: 4),
              Text('以上设备上的全部数据将被清除且无法恢复。',
                  style: TextStyle(fontSize: 12, color: a7.t1)),
            ],
          ),
        ),
        if (d.is4Kn) ...[
          const SizedBox(height: 10),
          _panel(
            a7,
            bg: a7.amber.withValues(alpha: 0.10),
            border: a7.amber.withValues(alpha: 0.42),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(Icons.memory, size: 16, color: a7.amber),
                const SizedBox(width: 9),
                Expanded(
                  child: Text(
                    '4Kn 设备（4096 字节逻辑扇区）：格式化已按 4096 字节扇区写入 BPB，'
                    '分区从 1MiB 对齐开始，不会再出现「文件系统认不出」的问题。\n'
                    '但 2015 年前的主板 BIOS 通常无法从 4Kn U 盘引导（UEFI 不受影响）——'
                    '目标机较老时请换传统 512e U 盘。',
                    style: TextStyle(fontSize: 11, color: a7.t2, height: 1.45),
                  ),
                ),
              ],
            ),
          ),
        ],
        const SizedBox(height: 12),
        if (!_freedosMode) _preWriteOptions(a7),
        _kv(
            a7,
            '写入镜像',
            _nonBootMode
                ? '非引导盘（仅格式化，无镜像）'
                : _freedosMode
                    ? 'FreeDOS 引导盘（无镜像）'
                    : _imagePath,
            mono: !_freedosMode && !_nonBootMode),
        if (_nonBootMode) ...[
          _kv(a7, '分区方案', _nbScheme.label),
          _kv(a7, '文件系统', _nbFs.label),
          _kv(a7, '卷标', _formatOptions.volumeLabel, mono: true),
        ],
        if (_mode?.liveFlavor != null)
          _kv(a7, '写入模式', _useIsoMode ? 'ISO 模式（可持久化）' : 'DD 原始写入'),
        if (_mode?.liveFlavor == null && (_mode?.isoModeAvailable ?? false))
          _kv(a7, '写入模式', _useIsoMode ? 'ISO 模式（手动，无持久化）' : 'DD 原始写入'),
        if (_mode?.liveFlavor != null)
          _kv(a7, '持久化分区',
              '$_persistGiB GiB（ext4 ${_mode!.liveFlavor!.volumeLabel}）'),
        if ((_mode?.liveFlavor != null || (_mode?.isoModeAvailable ?? false)) &&
            _useIsoMode) ...[
          _kv(a7, '分区方案', _isoScheme.label),
          _kv(a7, '目标系统', _isoTarget.label),
        ],
        if (_selected?.is4Kn ?? false)
          _kv(a7, '扇区对齐', '4Kn（4096 字节逻辑扇区）· 已按 4096 格式化'),
        if (_mode?.mode == FlashWriteMode.windowsIso && _target != null) ...[
          _kv(a7, '分区方案', _target!.scheme.label),
          _kv(
              a7,
              '文件系统',
              _target!.fs == 'ntfs'
                  ? 'NTFS（免拆分）'
                  : _esdExportHint
                      ? 'FAT32（ESD 转 WIM 后拆分）'
                      : 'FAT32（超限自动拆分）'),
          if (_wtgMode) _kv(a7, '便携模式', 'Windows To Go（系统装到分区）'),
          if (_vhdMode) _kv(a7, '便携模式', 'VHD（$_vhdGiB GiB 虚拟磁盘文件）'),
          _kv(
            a7,
            '引导方式',
            _target!.target == TargetSystem.bios
                ? (_target!.dualBoot
                    ? 'BIOS 或 UEFI（双引导）· GRUB + UEFI:NTFS'
                    : '仅 BIOS（Legacy）· GRUB 链式引导')
                : _target!.ntfsUefi
                    ? 'UEFI:NTFS · 微软签名引导器，含 Secure Boot'
                    : 'UEFI · 含 Secure Boot',
          ),
          if (_wueOptions.selectedLabels.isNotEmpty)
            _kv(a7, '体验定制', _wueOptions.selectedLabels.join(' / ')),
          _kv(a7, '卷标', _formatOptions.volumeLabel, mono: true),
          _kv(a7, '簇大小', '$_clusterKiB KiB（512B/扇区）'),
          _kv(a7, '格式化', _quickFormat ? '快速格式化' : '完全格式化（先清零分区）'),
          if (_preHash != null) _kv(a7, '镜像 SHA-256', _preHash!, mono: true),
        ],
        const SizedBox(height: 10),
        Text('请输入设备节点末段「$expectSeg」以确认：',
            style: TextStyle(fontSize: 12.5, color: a7.t2)),
        const SizedBox(height: 8),
        TextField(
          key: const Key('usb-confirm-node'),
          controller: _confirmCtrl,
          autofocus: true,
          onChanged: (_) => setState(() {}),
          style: TextStyle(fontSize: 14, color: a7.t1, fontFamily: 'monospace'),
          decoration: InputDecoration(
            isDense: true,
            contentPadding:
                const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            hintText: expectSeg,
            prefixIcon: inputOk
                ? Icon(Icons.check_circle, size: 18, color: a7.green)
                : null,
            border: OutlineInputBorder(borderRadius: BorderRadius.circular(9)),
            focusedBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(9),
              borderSide:
                  BorderSide(color: inputOk ? a7.green : a7.brand, width: 1.6),
            ),
          ),
        ),
        if (inputOk)
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Text('已确认，可以开始写入。',
                style: TextStyle(fontSize: 11.5, color: a7.green)),
          ),
      ],
    );
  }

  // ── 写入前选项（对标 Rufus：彻底擦除 / 坏块检测）──────────────────────
  Widget _preWriteOptions(A7Theme a7) {
    return _panel(
      a7,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('写入前选项（写入将销毁全部数据，以下为额外的磁盘处理）',
              style: TextStyle(
                  fontSize: 11.5, fontWeight: FontWeight.w700, color: a7.t3)),
          const SizedBox(height: 10),
          Row(
            children: [
              _optionToggle(a7, '彻底擦除（全盘清零）',
                  selected: _wipe,
                  enabled: _badblocks == 0,
                  onTap: () => setState(() => _wipe = !_wipe)),
              const SizedBox(width: 8),
              if (_badblocks > 0)
                Text('坏块检测已含擦除效果',
                    style: TextStyle(fontSize: 10.5, color: a7.t4)),
            ],
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              _optionToggle(a7, '检测坏块',
                  selected: _badblocks > 0,
                  enabled: true,
                  onTap: () =>
                      setState(() => _badblocks = _badblocks > 0 ? 0 : 1)),
              if (_badblocks > 0) ...[
                const SizedBox(width: 8),
                for (var n = 1; n <= 4; n++) ...[
                  const SizedBox(width: 6),
                  _segChip(a7, '$n',
                      selected: _badblocks == n,
                      enabled: true,
                      onTap: () => setState(() => _badblocks = n)),
                ],
                const SizedBox(width: 8),
                Text('轮（随机模式写+校验，大容量盘耗时较长）',
                    style: TextStyle(fontSize: 10.5, color: a7.t4)),
              ],
            ],
          ),
        ],
      ),
    );
  }

  Widget _optionToggle(
    A7Theme a7,
    String label, {
    required bool selected,
    required bool enabled,
    required VoidCallback onTap,
  }) {
    return InkWell(
      borderRadius: BorderRadius.circular(7),
      onTap: enabled ? onTap : null,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 16,
            height: 16,
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(4),
              border:
                  Border.all(color: selected ? a7.brand : a7.line, width: 1.4),
              color: selected ? a7.brand : Colors.transparent,
            ),
            child:
                selected ? Icon(Icons.check, size: 11, color: a7.panel) : null,
          ),
          const SizedBox(width: 8),
          Text(label,
              style: TextStyle(
                  fontSize: 12,
                  color: enabled ? (selected ? a7.t1 : a7.t2) : a7.t4)),
        ],
      ),
    );
  }

  // ── 步骤 4：写入进度 ──────────────────────────────────────────────────
  Widget _buildWriting(A7Theme a7) {
    final p = _progress;
    final pct = ((p?.pct ?? 0) * 100).clamp(0.0, 100.0);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Center(
          child: Text(
            p?.stage == FlashStage.hashing
                ? '校验 ${pct.toStringAsFixed(0)}%'
                : '${pct.toStringAsFixed(0)}%',
            style: TextStyle(
                fontSize: 44,
                fontWeight: FontWeight.w900,
                color: a7.brand,
                height: 1.1),
          ),
        ),
        const SizedBox(height: 4),
        Center(
          child: Text(p?.detail ?? '',
              style: TextStyle(fontSize: 12.5, color: a7.t2)),
        ),
        const SizedBox(height: 16),
        ClipRRect(
          borderRadius: BorderRadius.circular(6),
          child: LinearProgressIndicator(
            value: (p?.pct ?? 0).clamp(0.0, 1.0),
            minHeight: 8,
            backgroundColor: a7.line,
            color: a7.brand,
          ),
        ),
        const SizedBox(height: 10),
        Row(children: [
          Text('阶段：${_stageLabel(p?.stage)}',
              style: TextStyle(fontSize: 12, color: a7.t3)),
          const Spacer(),
          if (_writeStart != null)
            Text('耗时 ${_fmtElapsed(DateTime.now().difference(_writeStart!))}',
                style: TextStyle(fontSize: 12, color: a7.t3)),
          if (p?.speed != null) ...[
            const SizedBox(width: 10),
            Text(p!.speed!, style: TextStyle(fontSize: 12, color: a7.t3)),
          ],
        ]),
        const SizedBox(height: 12),
        _panel(
          a7,
          bg: a7.amberSoft,
          border: a7.amber.withValues(alpha: 0.35),
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
          child: Row(
            children: [
              Icon(Icons.usb_off, size: 14, color: a7.amber),
              const SizedBox(width: 8),
              Text('写入过程中请勿拔出设备或关闭应用',
                  style: TextStyle(fontSize: 11.5, color: a7.amber)),
            ],
          ),
        ),
        const SizedBox(height: 10),
        _logPanel(a7),
      ],
    );
  }

  // ── 步骤 5：结果 ──────────────────────────────────────────────────────
  Widget _buildResult(A7Theme a7) {
    final r = _result!;
    final ok = r.ok;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Center(
          child: Container(
            width: 64,
            height: 64,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: ok ? a7.greenSoft : a7.redSoft,
              border: Border.all(color: ok ? a7.green : a7.red, width: 1.6),
            ),
            child: Icon(
              ok ? Icons.check : Icons.close,
              size: 34,
              color: ok ? a7.green : a7.red,
            ),
          ),
        ),
        const SizedBox(height: 14),
        Center(
          child: Text(
            ok ? '启动盘制作完成' : '制作失败',
            style: TextStyle(
                fontSize: 16, fontWeight: FontWeight.w800, color: a7.t1),
          ),
        ),
        const SizedBox(height: 6),
        Center(
          child: Text(r.message,
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 12.5, color: a7.t2)),
        ),
        const SizedBox(height: 14),
        if (ok && _freedosMode)
          _panel(
            a7,
            child: Row(
              children: [
                Icon(Icons.verified, size: 16, color: a7.green),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                      'FreeDOS 引导盘制作完成。老机器上选择该盘 BIOS/Legacy 启动即可进入 DOS 环境。',
                      style: TextStyle(fontSize: 12, color: a7.t2)),
                ),
              ],
            ),
          ),
        if (_nonBootMode)
          _panel(
            a7,
            child: Row(
              children: [
                Icon(Icons.verified, size: 16, color: a7.green),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                      '已按 ${_nbScheme.label} + ${_nbFs.label} 完成格式化，'
                      '该盘不含引导代码，可直接作为数据盘使用。',
                      style: TextStyle(fontSize: 12, color: a7.t2)),
                ),
              ],
            ),
          ),
        if (_useIsoMode)
          _panel(
            a7,
            child: Row(
              children: [
                Icon(Icons.verified, size: 16, color: a7.green),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                      'ISO 模式完成：Live 环境中的改动会保存到 '
                      '$_persistGiB GiB 持久化分区（重启后仍然保留）。',
                      style: TextStyle(fontSize: 12, color: a7.t2)),
                ),
              ],
            ),
          ),
        if (ok &&
            !_freedosMode &&
            !_useIsoMode &&
            _mode?.mode == FlashWriteMode.ddImage)
          _panel(
            a7,
            child: Row(
              children: [
                Icon(Icons.verified, size: 16, color: a7.green),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                      _grubIsoFix
                          ? '写入内容已通过 SHA-256 读回校验，并已写入 GRUB BIOS 修补引导代码。'
                          : '写入内容已通过 SHA-256 读回校验，可安全用于引导。',
                      style: TextStyle(fontSize: 12, color: a7.t2)),
                ),
              ],
            ),
          ),
        if (ok && _mode?.mode == FlashWriteMode.windowsIso)
          _panel(
            a7,
            child: Row(
              children: [
                Icon(Icons.verified, size: 16, color: a7.green),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    (_target?.target == TargetSystem.bios)
                        ? '目标设备以 BIOS/Legacy 方式引导（GRUB 链式 bootmgr）；'
                            '盘尾附 UEFI:NTFS 分区，UEFI 机器亦可引导。'
                        : (_target?.ntfsUefi ?? false)
                            ? '目标设备以 UEFI:NTFS 方式引导（微软签名引导器，'
                                'Secure Boot 可用，install 镜像免拆分）。'
                            : '目标设备以 UEFI（含 Secure Boot）方式引导；'
                                '需要 Legacy BIOS 请重新制作并选择 BIOS（Legacy）。',
                    style: TextStyle(fontSize: 12, color: a7.t2),
                  ),
                ),
              ],
            ),
          ),
        const SizedBox(height: 10),
        _logPanel(a7),
      ],
    );
  }

  String _fmtElapsed(Duration d) {
    final m = d.inMinutes.remainder(60).toString().padLeft(2, '0');
    final sec = d.inSeconds.remainder(60).toString().padLeft(2, '0');
    return d.inHours > 0 ? '${d.inHours}:$m:$sec' : '$m:$sec';
  }

  String _stageLabel(FlashStage? s) => switch (s) {
        FlashStage.hashing => '计算校验值',
        FlashStage.wiping => '全盘清零',
        FlashStage.badblocks => '坏块检测',
        FlashStage.partitioning => '分区与格式化',
        FlashStage.writing => '写入',
        FlashStage.splitting => '拆分 install.wim',
        FlashStage.extracting => '提取镜像内容',
        FlashStage.benchmarking => '设备测速',
        FlashStage.verifyingCapacity => '容量验证',
        FlashStage.finishing => '收尾',
        FlashStage.verifying => '读回校验',
        FlashStage.finished => '完成',
        FlashStage.cancelled => '已取消',
        FlashStage.failed => '失败',
        null => '—',
      };
}
