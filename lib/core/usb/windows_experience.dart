import 'dart:io';

/// 从宿主环境推导出的 Windows 区域设置（Rufus WUE 的 International-Core 五项）。
class WindowsLocaleInfo {
  const WindowsLocaleInfo({
    required this.inputLocale,
    required this.systemLocale,
    required this.userLocale,
    required this.uiLanguage,
    required this.uiLanguageFallback,
  });

  final String inputLocale;
  final String systemLocale;
  final String userLocale;
  final String uiLanguage;
  final String uiLanguageFallback;
}

/// Windows 体验定制（对标 Rufus 的 "Windows User Experience" 对话框）。
///
/// 实现路径与 Rufus src/wue.c 一致：生成 unattend.xml 并用 wimlib 注入
/// `sources/boot.wim` 的 `\Windows\Panther\unattend.xml`，由 Windows 安装器
/// 自动应用。不直接改写 install.wim 注册表，避免破坏签名/哈希。
class WindowsExperienceOptions {
  /// 移除 4GB 内存 / Secure Boot / TPM 2.0 要求（LabConfig）。
  final bool bypassRequirements;

  /// 移除强制在线 Microsoft 账户要求（BypassNRO）。
  final bool bypassOnlineAccount;

  /// 禁用数据收集，跳过隐私提问（ProtectYourPC=3）。
  final bool disableDataCollection;

  /// 用当前用户名创建本地管理员账户（空密码，首次登录改密）。
  final bool setLocalAccount;

  /// 使用当前系统的时区设置。
  final bool copyRegional;

  /// 复制区域格式、键盘布局与 OOBE 语言（International-Core 五项）。
  final bool copyLocale;

  /// 键盘布局（如 `0804:00000804` / `0409:00000409`）。
  final String inputLocale;

  /// 系统区域（BCP-47，如 `zh-CN`）。
  final String systemLocale;

  /// 用户区域（BCP-47）。
  final String userLocale;

  /// OOBE 显示语言（BCP-47）。
  final String uiLanguage;

  /// OOBE 回退语言（BCP-47）。
  final String uiLanguageFallback;

  /// 本地账户名（setLocalAccount 时生效）。
  final String username;

  /// 时区（Windows 名称；由 [detectWindowsTimeZone] 或 UI 提供）。
  final String timeZone;

  /// 使用镜像中 Windows CA 2023 签名的 EFI 引导器（需 Windows 11 25H2+）。
  final bool useCa2023Bootloaders;

  /// NTFS 目标上按最终大小重新创建关键引导文件，规避 AMI UEFI NTFS
  /// 驱动读取碎片化文件时返回错误数据的问题（Rufus 4.16 同款策略）。
  final bool amiNtfsContinuousWrite;

  // ── Rufus 4.15/4.16 QoL 选项 ─────────────────────────────────────────
  final bool removeOneDrive;
  final bool removeOutlook;
  final bool removeTeams;
  final bool disableCopilot;
  final bool disableFastStartup;
  final bool disableConsumerFeatures;
  final bool disableStartAds;
  final bool disableNewsFeeds;
  final bool hideEdgeFirstRun;
  final bool restoreClassicContextMenu;
  final bool moreStartPins;
  final bool collapseSearchBox;

  const WindowsExperienceOptions({
    this.bypassRequirements = false,
    this.bypassOnlineAccount = false,
    this.disableDataCollection = false,
    this.setLocalAccount = false,
    this.copyRegional = false,
    this.copyLocale = false,
    this.inputLocale = '',
    this.systemLocale = '',
    this.userLocale = '',
    this.uiLanguage = '',
    this.uiLanguageFallback = '',
    this.username = '',
    this.timeZone = 'UTC',
    this.useCa2023Bootloaders = false,
    this.amiNtfsContinuousWrite = true,
    this.removeOneDrive = false,
    this.removeOutlook = false,
    this.removeTeams = false,
    this.disableCopilot = false,
    this.disableFastStartup = false,
    this.disableConsumerFeatures = false,
    this.disableStartAds = false,
    this.disableNewsFeeds = false,
    this.hideEdgeFirstRun = false,
    this.restoreClassicContextMenu = false,
    this.moreStartPins = false,
    this.collapseSearchBox = false,
  });

  bool get hasAny =>
      bypassRequirements ||
      bypassOnlineAccount ||
      disableDataCollection ||
      setLocalAccount ||
      copyRegional ||
      copyLocale ||
      removeOneDrive ||
      removeOutlook ||
      removeTeams ||
      disableCopilot ||
      disableFastStartup ||
      disableConsumerFeatures ||
      disableStartAds ||
      disableNewsFeeds ||
      hideEdgeFirstRun ||
      restoreClassicContextMenu ||
      moreStartPins ||
      collapseSearchBox;

  /// 可在确认页展示的所有已选项目（含不写 unattend 的两项）。
  List<String> get selectedLabels {
    final out = <String>[];
    void add(bool on, String label) {
      if (on) out.add(label);
    }

    add(bypassRequirements, '绕过硬件要求');
    add(bypassOnlineAccount, '跳过在线账户');
    add(disableDataCollection, '禁用数据收集');
    add(setLocalAccount, '本地账户');
    add(copyRegional, '当前时区');
    add(copyLocale, '区域 / 键盘 / OOBE 语言');
    add(useCa2023Bootloaders, 'CA 2023 引导器');
    if (amiNtfsContinuousWrite) out.add('AMI NTFS 连续写入');
    add(removeOneDrive, '移除 OneDrive');
    add(removeOutlook, '移除 Outlook');
    add(removeTeams, '移除 Teams');
    add(disableCopilot, '禁用 Copilot');
    add(disableFastStartup, '禁用快速启动');
    add(disableConsumerFeatures, '禁用消费者功能');
    add(disableStartAds, '关闭开始菜单广告');
    add(disableNewsFeeds, '关闭资讯流');
    add(hideEdgeFirstRun, '跳过 Edge 首启');
    add(restoreClassicContextMenu, '经典右键菜单');
    add(moreStartPins, '更多开始菜单固定项');
    add(collapseSearchBox, '搜索框折叠');
    return out;
  }

  /// Rufus 的非法账户名黑名单（本地化 Administrator 等）。
  static const _unallowedNames = {
    'administrator', 'järjestelmänvalvoja', 'administrateur', 'rendszergazda',
    'administrador', 'администратор', 'administratör', 'guest',
    'defaultaccount', 'wdagutilityaccount', 'helpassistant', 'krbtgt',
    'local', 'none', 'system',
  };

  /// 清理账户名：首尾空格、非法字符替换为下划线、黑名单返回空。
  static String sanitizeUsername(String raw) {
    final s = raw.trim();
    if (_unallowedNames.contains(s.toLowerCase())) return '';
    return s.replaceAll(RegExp(r'[^A-Za-z0-9._\-]'), '_');
  }

  static String _esc(String s) => s
      .replaceAll('&', '&amp;')
      .replaceAll('<', '&lt;')
      .replaceAll('>', '&gt;')
      .replaceAll('"', '&quot;')
      .replaceAll("'", '&apos;');

  /// 读取当前系统时区并映射为 Windows 时区名（不完整映射，未命中回 UTC）。
  static String detectWindowsTimeZone() {
    const map = {
      'Asia/Shanghai': 'China Standard Time',
      'Asia/Hong_Kong': 'Hong Kong Standard Time',
      'Asia/Taipei': 'Taipei Standard Time',
      'Asia/Tokyo': 'Tokyo Standard Time',
      'Asia/Seoul': 'Korea Standard Time',
      'Asia/Singapore': 'Singapore Standard Time',
      'Asia/Dubai': 'Arabian Standard Time',
      'Europe/London': 'GMT Standard Time',
      'Europe/Berlin': 'W. Europe Standard Time',
      'Europe/Paris': 'Romance Standard Time',
      'America/New_York': 'Eastern Standard Time',
      'America/Los_Angeles': 'Pacific Standard Time',
      'America/Chicago': 'Central Standard Time',
      'Australia/Sydney': 'AUS Eastern Standard Time',
      'UTC': 'UTC',
    };
    String iana;
    try {
      final tz = Platform.environment['TZ'];
      if (tz != null && tz.isNotEmpty) {
        iana = tz;
      } else {
        final link = File('/etc/localtime').resolveSymbolicLinksSync();
        final idx = link.lastIndexOf('/zoneinfo/');
        iana = idx >= 0 ? link.substring(idx + 10) : 'UTC';
      }
    } catch (_) {
      iana = 'UTC';
    }
    return map[iana] ?? 'UTC';
  }

  /// 从 LANG/LC_ALL 推导 Windows 的键盘布局与区域格式。
  ///
  /// 不做注册表读取（Linux 上没有 Windows 用户配置）；只覆盖常见语言，
  /// 未命中回退 en-US，并在 UI 中作为「推测值」展示。
  static WindowsLocaleInfo detectWindowsLocale([Map<String, String>? env]) {
    const map = <String, (String, String)>{
      'zh_CN': ('0804:00000804', 'zh-CN'),
      'zh_TW': ('0404:00000404', 'zh-TW'),
      'en_US': ('0409:00000409', 'en-US'),
      'en_GB': ('0809:00000809', 'en-GB'),
      'ja_JP': ('0411:00000411', 'ja-JP'),
      'ko_KR': ('0412:00000412', 'ko-KR'),
      'de_DE': ('0407:00000407', 'de-DE'),
      'fr_FR': ('040c:0000040c', 'fr-FR'),
      'es_ES': ('0c0a:00000c0a', 'es-ES'),
      'ru_RU': ('0419:00000419', 'ru-RU'),
    };
    final source = env ?? Platform.environment;
    final raw = source['LC_ALL'] ?? source['LANG'] ?? 'en_US.UTF-8';
    final normalized = raw.split('.').first.replaceAll('-', '_');
    final parts = normalized.split('_');
    final key = parts.length >= 2 ? '${parts[0]}_${parts[1]}' : normalized;
    final hit = map[key] ?? map['en_US']!;
    return WindowsLocaleInfo(
      inputLocale: hit.$1,
      systemLocale: hit.$2,
      userLocale: hit.$2,
      uiLanguage: hit.$2,
      uiLanguageFallback: hit.$2,
    );
  }

  /// Rufus 用于「更多开始菜单固定项」的 VisiblePlaces 二进制值。
  static const _visiblePlacesBase64 =
      'ztU0LVr6Q0WC8iLm6vd3PC+zZ+PeiVVDv85h83sYqTe8JIoUDNaJQqCAbtm7okiCRIF1/'
      'g0IrkKL2jTtl7ZjlEqwvXRK+WhPi9ZDmAcdqLyGCHNSqlFDQp97J3ZYRlnU';

  static String _reg(String key, String name, int value) =>
      'reg add "$key" /v $name /t REG_DWORD /d $value /f';

  static void _runSync(StringBuffer sb, String path, int order) {
    sb
      ..writeln('        <RunSynchronousCommand wcm:action="add">')
      ..writeln('          <Order>$order</Order>')
      ..writeln('          <Path>${_esc(path)}</Path>')
      ..writeln('        </RunSynchronousCommand>');
  }

  static void _firstLogon(StringBuffer sb, String command, int order) {
    sb
      ..writeln('        <SynchronousCommand wcm:action="add">')
      ..writeln('          <Order>$order</Order>')
      ..writeln('          <CommandLine>${_esc(command)}</CommandLine>')
      ..writeln('          <Description>A7 Windows customization</Description>')
      ..writeln('          <RequiresUserInput>false</RequiresUserInput>')
      ..writeln('        </SynchronousCommand>');
  }

  static String _removeAppx(String name) =>
      'powershell -NoProfile -NonInteractive -Command '
      '"Get-AppxProvisionedPackage -Online | '
      "Where-Object {\$_.PackageName -like '*$name*'} | "
      'Remove-AppxProvisionedPackage -Online"';

  /// 生成 unattend.xml；无选项时返回空串（不注入）。
  String toXml() {
    if (!hasAny) return '';
    final sb = StringBuffer()
      ..writeln('<?xml version="1.0" encoding="utf-8"?>')
      ..writeln('<unattend xmlns="urn:schemas-microsoft-com:unattend">');

    // windowsPE：硬件要求绕过（Rufus 的 LabConfig 路径）。
    if (bypassRequirements) {
      sb
        ..writeln('  <settings pass="windowsPE">')
        ..writeln('    <component name="Microsoft-Windows-Setup" '
            'processorArchitecture="amd64" language="neutral" '
            'xmlns:wcm="http://schemas.microsoft.com/WMIConfig/2002/State" '
            'xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance" '
            'publicKeyToken="31bf3856ad364e35" versionScope="nonSxS">')
        ..writeln('      <RunSynchronous>');
      var order = 1;
      for (final name in [
        'BypassTPMCheck',
        'BypassSecureBootCheck',
        'BypassRAMCheck'
      ]) {
        _runSync(
          sb,
          _reg(r'HKLM\SYSTEM\Setup\LabConfig', name, 1),
          order++,
        );
      }
      sb
        ..writeln('      </RunSynchronous>')
        ..writeln('    </component>')
        ..writeln('  </settings>');
    }

    // specialize：HKLM 策略与应用清理。
    final specialize = <String>[];
    if (bypassOnlineAccount) {
      specialize.add(_reg(
        r'HKLM\Software\Microsoft\Windows\CurrentVersion\OOBE',
        'BypassNRO',
        1,
      ));
    }
    if (removeOneDrive) {
      specialize.add(_reg(
        r'HKLM\Software\Policies\Microsoft\Windows\OneDrive',
        'DisableFileSyncNGSC',
        1,
      ));
      specialize.add(
        'cmd /c del /f /q "%SystemRoot%\\System32\\OneDriveSetup.exe" '
        '& del /f /q "%SystemRoot%\\SysWOW64\\OneDriveSetup.exe"',
      );
    }
    if (removeOutlook) specialize.add(_removeAppx('Outlook'));
    if (removeTeams) {
      specialize.add(_removeAppx('Teams'));
      specialize.add(_reg(
        r'HKLM\Software\Microsoft\Windows\CurrentVersion\Communications',
        'ConfigureChatAutoInstall',
        0,
      ));
    }
    if (disableFastStartup) {
      specialize.add(_reg(
        r'HKLM\System\CurrentControlSet\Control\Session Manager\Power',
        'HiberbootEnabled',
        0,
      ));
    }
    if (disableCopilot) {
      specialize.add(_reg(
        r'HKLM\Software\Policies\Microsoft\Windows\WindowsCopilot',
        'TurnOffWindowsCopilot',
        1,
      ));
    }
    if (disableConsumerFeatures) {
      specialize.add(_reg(
        r'HKLM\Software\Policies\Microsoft\Windows\CloudContent',
        'DisableWindowsConsumerFeatures',
        1,
      ));
      specialize.add(_reg(
        r'HKLM\Software\Policies\Microsoft\Windows\Device Metadata',
        'PreventDeviceMetadataFromNetwork',
        1,
      ));
    }
    if (disableNewsFeeds) {
      specialize.add(_reg(
        r'HKLM\Software\Policies\Microsoft\Dsh',
        'AllowNewsAndInterests',
        0,
      ));
      specialize.add(_reg(
        r'HKLM\Software\Policies\Microsoft\Windows\Windows Feeds',
        'EnableFeeds',
        0,
      ));
    }
    if (hideEdgeFirstRun) {
      specialize.add(_reg(
        r'HKLM\Software\Policies\Microsoft\Edge',
        'HideFirstRunExperience',
        1,
      ));
    }
    if (specialize.isNotEmpty) {
      sb
        ..writeln('  <settings pass="specialize">')
        ..writeln('    <component name="Microsoft-Windows-Deployment" '
            'processorArchitecture="amd64" language="neutral" '
            'xmlns:wcm="http://schemas.microsoft.com/WMIConfig/2002/State" '
            'xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance" '
            'publicKeyToken="31bf3856ad364e35" versionScope="nonSxS">')
        ..writeln('      <RunSynchronous>');
      for (var i = 0; i < specialize.length; i++) {
        _runSync(sb, specialize[i], i + 1);
      }
      sb
        ..writeln('      </RunSynchronous>')
        ..writeln('    </component>')
        ..writeln('  </settings>');
    }

    // oobeSystem：隐私、账户、时区与首次登录的 HKCU 选项。
    final firstLogon = <String>[];
    if (disableCopilot) {
      firstLogon.add(_reg(
        r'HKCU\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced',
        'ShowCopilotButton',
        0,
      ));
    }
    if (disableStartAds) {
      firstLogon.add(_reg(
        r'HKCU\Software\Microsoft\Windows\CurrentVersion\ContentDeliveryManager',
        'SystemPaneSuggestionsEnabled',
        0,
      ));
      firstLogon.add(_reg(
        r'HKCU\Software\Microsoft\Windows\CurrentVersion\Search',
        'BingSearchEnabled',
        0,
      ));
    }
    if (collapseSearchBox) {
      firstLogon.add(_reg(
        r'HKCU\Software\Microsoft\Windows\CurrentVersion\Search',
        'SearchboxTaskbarMode',
        1,
      ));
    }
    if (moreStartPins) {
      firstLogon.add(_reg(
        r'HKCU\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced',
        'Start_Layout',
        1,
      ));
      firstLogon.add(
        'PowerShell -NonInteractive -WindowStyle Hidden -Command '
        '"Set-ItemProperty -Path '
        "'Registry::HKEY_CURRENT_USER\\Software\\Microsoft\\Windows\\CurrentVersion\\Start' "
        "-Name 'VisiblePlaces' -Value "
        "\$([convert]::FromBase64String('$_visiblePlacesBase64')) -Type 'Binary'\"",
      );
    }
    if (restoreClassicContextMenu) {
      firstLogon.add(
        r'reg add "HKCU\Software\Classes\CLSID\{86ca1aa0-34aa-4e8b-a509-50c905bae2a2}\InprocServer32" /ve /f',
      );
    }
    final needInternational = copyLocale &&
        inputLocale.isNotEmpty &&
        systemLocale.isNotEmpty;
    final needShellSetup = disableDataCollection ||
        setLocalAccount ||
        copyRegional ||
        firstLogon.isNotEmpty;
    if (needInternational || needShellSetup) {
      final name = sanitizeUsername(username);
      sb.writeln('  <settings pass="oobeSystem">');
      if (needInternational) {
        sb
          ..writeln('    <component name="Microsoft-Windows-International-Core" '
              'processorArchitecture="amd64" language="neutral" '
              'xmlns:wcm="http://schemas.microsoft.com/WMIConfig/2002/State" '
              'xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance" '
              'publicKeyToken="31bf3856ad364e35" versionScope="nonSxS">')
          ..writeln('      <InputLocale>${_esc(inputLocale)}</InputLocale>')
          ..writeln('      <SystemLocale>${_esc(systemLocale)}</SystemLocale>')
          ..writeln('      <UserLocale>${_esc(userLocale)}</UserLocale>')
          ..writeln('      <UILanguage>${_esc(uiLanguage)}</UILanguage>')
          ..writeln('      <UILanguageFallback>'
              '${_esc(uiLanguageFallback)}</UILanguageFallback>')
          ..writeln('    </component>');
      }
      if (needShellSetup) {
        sb.writeln('    <component name="Microsoft-Windows-Shell-Setup" '
            'processorArchitecture="amd64" language="neutral" '
            'xmlns:wcm="http://schemas.microsoft.com/WMIConfig/2002/State" '
            'xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance" '
            'publicKeyToken="31bf3856ad364e35" versionScope="nonSxS">');
      if (disableDataCollection) {
        sb
          ..writeln('      <OOBE>')
          ..writeln('        <HideEULAPage>true</HideEULAPage>')
          ..writeln('        <ProtectYourPC>3</ProtectYourPC>')
          ..writeln('      </OOBE>');
      }
      if (setLocalAccount && name.isNotEmpty) {
        sb
          ..writeln('      <UserAccounts>')
          ..writeln('        <LocalAccounts>')
          ..writeln('          <LocalAccount wcm:action="add">')
          ..writeln('            <Name>${_esc(name)}</Name>')
          ..writeln('            <DisplayName>${_esc(name)}</DisplayName>')
          ..writeln('            <Group>Administrators;Power Users</Group>')
          ..writeln('            <Password>')
          // Base64(UTF-16LE "Password")，Rufus 同款空密码初始化值。
          ..writeln('              <Value>UABhAHMAcwB3AG8AcgBkAA==</Value>')
          ..writeln('              <PlainText>false</PlainText>')
          ..writeln('            </Password>')
          ..writeln('          </LocalAccount>')
          ..writeln('        </LocalAccounts>')
          ..writeln('      </UserAccounts>');
      }
      if (copyRegional) {
        sb.writeln('      <TimeZone>${_esc(timeZone)}</TimeZone>');
      }
      if (firstLogon.isNotEmpty) {
        sb.writeln('      <FirstLogonCommands>');
        for (var i = 0; i < firstLogon.length; i++) {
          _firstLogon(sb, firstLogon[i], i + 1);
        }
        sb.writeln('      </FirstLogonCommands>');
      }
        sb.writeln('    </component>');
      }
      sb.writeln('  </settings>');
    }
    sb.writeln('</unattend>');
    return sb.toString();
  }
}
