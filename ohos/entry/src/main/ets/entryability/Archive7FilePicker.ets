import { common } from '@kit.AbilityKit';
import { picker, fileIo } from '@kit.CoreFileKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { FlutterEngine, MethodCall, MethodCallHandler, MethodChannel, MethodResult } from '@ohos/flutter_ohos';

/**
 * ARCHIVE 7 —— 鸿蒙端文件选择器桥接。
 *
 * 通过 MethodChannel('com.archive7.studio/file_picker') 向 Dart 侧提供：
 * - pickFile        单选文件
 * - pickFiles       多选文件
 * - pickDirectory   选目录
 * - pickSaveLocation 另存为（选目录 + 名称，由 Dart 侧拼装）
 *
 * 底层使用 `@kit.CoreFileKit` 的 picker（DocumentViewPicker）。
 */
const DOMAIN: number = 0x0000;
const TAG: string = 'Archive7Picker';

/** 选择结果（ArkTS 严格模式要求显式类型）。 */
interface PickedInfo {
  path: string;
  name: string;
  directory: string;
  size: number;
}

/** 多个选择结果。 */
interface PickedList {
  paths: PickedInfo[];
}

/** 方法参数。 */
interface PickArgs {
  extensions?: string[];
}

/** 过滤器描述。 */
interface FilterSpec {
  name: string;
  extensions: string[];
}

/** MethodCallHandler 实现（ArkTS 不接受裸 lambda 作为接口实现）。 */
class PickerHandler implements MethodCallHandler {
  private context: common.UIAbilityContext;

  constructor(context: common.UIAbilityContext) {
    this.context = context;
  }

  onMethodCall(call: MethodCall, result: MethodResult): void {
    Archive7FilePicker.handle(call, result, this.context);
  }
}

export class Archive7FilePicker {
  private static channel: MethodChannel | null = null;

  /** 在 Flutter 引擎初始化时注册通道。 */
  static register(engine: FlutterEngine, context: common.UIAbilityContext): void {
    const channel = new MethodChannel(engine.dartExecutor, 'com.archive7.studio/file_picker');
    channel.setMethodCallHandler(new PickerHandler(context));
    Archive7FilePicker.channel = channel;
    hilog.info(DOMAIN, TAG, 'file_picker channel registered');
  }

  static async handle(
    call: MethodCall,
    result: MethodResult,
    context: common.UIAbilityContext,
  ): Promise<void> {
    const method: string = call.method;
    const args = call.argument as PickArgs | undefined;

    try {
      switch (method) {
        case 'pickFile': {
          const picked = await Archive7FilePicker.selectOne(args, false);
          result.success(picked);
          break;
        }
        case 'pickFiles': {
          const picked = await Archive7FilePicker.selectMany(args);
          const list: PickedList = { paths: picked };
          result.success(list);
          break;
        }
        case 'pickDirectory': {
          const picked = await Archive7FilePicker.selectOne(args, true);
          result.success(picked);
          break;
        }
        case 'pickSaveLocation': {
          const picked = await Archive7FilePicker.selectOne(args, true);
          result.success(picked);
          break;
        }
        default:
          result.notImplemented();
          break;
      }
    } catch (e) {
      const err = e as BusinessError;
      hilog.error(DOMAIN, TAG, 'pick failed: %{public}s', err.message);
      result.error('PICKER_ERROR', err.message ?? 'unknown', null);
    }
  }

  /** 选择单个文件或目录。 */
  private static async selectOne(
    args: PickArgs | undefined,
    directory: boolean,
  ): Promise<PickedInfo | null> {
    const options = new picker.DocumentSelectOptions();
    options.maxSelectNumber = 1;
    if (!directory) {
      options.fileSuffixFilters = Archive7FilePicker.buildSuffixes(args);
    }

    const docPicker = new picker.DocumentViewPicker();
    const uris = await docPicker.select(options);
    if (!uris || uris.length === 0) {
      return null;
    }
    return Archive7FilePicker.describe(uris[0], directory);
  }

  /** 选择多个文件。 */
  private static async selectMany(args: PickArgs | undefined): Promise<PickedInfo[]> {
    const options = new picker.DocumentSelectOptions();
    options.maxSelectNumber = 100;
    options.fileSuffixFilters = Archive7FilePicker.buildSuffixes(args);

    const docPicker = new picker.DocumentViewPicker();
    const uris = await docPicker.select(options);
    if (!uris || uris.length === 0) {
      return [];
    }
    const out: PickedInfo[] = [];
    for (const uri of uris) {
      const d = Archive7FilePicker.describe(uri, false);
      out.push(d);
    }
    return out;
  }

  /** 把 URI 转成可读的文件信息。 */
  private static describe(uri: string, directory: boolean): PickedInfo {
    // URI 形如 file://docs/xxx，去掉 scheme 前缀得到沙箱内路径
    const path = Archive7FilePicker.uriToPath(uri);
    const name = path.substring(path.lastIndexOf('/') + 1);
    const dir = path.substring(0, path.lastIndexOf('/'));

    let size = -1;
    if (!directory) {
      try {
        const stat = fileIo.statSync(path);
        size = stat.size;
      } catch (e) {
        size = -1;
      }
    }

    return { path: path, name: name, directory: dir, size: size };
  }

  /** URI → 沙箱路径。 */
  private static uriToPath(uri: string): string {
    let p = uri;
    if (p.startsWith('file://')) {
      p = p.substring('file://'.length);
    }
    return p;
  }

  /** 构造后缀过滤器（DocumentSelectOptions 接受 string[]）。 */
  private static buildSuffixes(args?: PickArgs): string[] {
    const exts = args?.extensions;
    if (!exts || exts.length === 0) {
      return [];
    }
    return exts.map((e) => e.startsWith('.') ? e : `.${e}`);
  }
}
