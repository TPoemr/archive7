import 'dart:io';

typedef PrivatePathRunner = Future<ProcessResult> Function(
  String executable,
  List<String> arguments, {
  Map<String, String>? environment,
});

const windowsPrivatePathScript = r'''
$ErrorActionPreference = 'Stop'
$path = $env:A7_PRIVATE_PATH
$item = Get-Item -LiteralPath $path -Force
if ($item.PSIsContainer) {
  $acl = New-Object System.Security.AccessControl.DirectorySecurity
  $flags = 'ContainerInherit,ObjectInherit'
} else {
  $acl = New-Object System.Security.AccessControl.FileSecurity
  $flags = 'None'
}
$acl.SetAccessRuleProtection($true, $false)
$identities = @(
  [System.Security.Principal.WindowsIdentity]::GetCurrent().User,
  [System.Security.Principal.SecurityIdentifier]::new('S-1-5-18')
)
foreach ($identity in $identities) {
  $rule = New-Object System.Security.AccessControl.FileSystemAccessRule(
    $identity, 'FullControl', $flags, 'None', 'Allow')
  $acl.AddAccessRule($rule)
}
$item.SetAccessControl($acl)
''';

void protectPrivatePathSync(FileSystemEntity entity) {
  final ProcessResult result;
  if (Platform.isWindows) {
    result = Process.runSync(
      'powershell.exe',
      ['-NoProfile', '-NonInteractive', '-Command', windowsPrivatePathScript],
      environment: {'A7_PRIVATE_PATH': entity.absolute.path},
    );
  } else {
    result = Process.runSync(
        'chmod', [entity is Directory ? '700' : '600', entity.path]);
  }
  if (result.exitCode != 0) {
    throw FileSystemException(
      'Unable to protect private path (${result.exitCode})',
      entity.path,
    );
  }
}

Future<void> protectPrivatePath(
  FileSystemEntity entity, {
  PrivatePathRunner? runner,
}) async {
  final run = runner ??
      (executable, arguments, {environment}) =>
          Process.run(executable, arguments, environment: environment);
  final ProcessResult result;
  if (Platform.isWindows) {
    result = await run(
      'powershell.exe',
      ['-NoProfile', '-NonInteractive', '-Command', windowsPrivatePathScript],
      environment: {'A7_PRIVATE_PATH': entity.absolute.path},
    );
  } else {
    result =
        await run('chmod', [entity is Directory ? '700' : '600', entity.path]);
  }
  if (result.exitCode != 0) {
    throw FileSystemException(
      'Unable to protect private path (${result.exitCode})',
      entity.path,
    );
  }
}
