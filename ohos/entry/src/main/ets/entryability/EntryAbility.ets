import { common } from '@kit.AbilityKit';
import { FlutterAbility, FlutterEngine } from '@ohos/flutter_ohos';
import { GeneratedPluginRegistrant } from '../plugins/GeneratedPluginRegistrant';
import { Archive7FilePicker } from './Archive7FilePicker';

export default class EntryAbility extends FlutterAbility {
  configureFlutterEngine(flutterEngine: FlutterEngine): void {
    super.configureFlutterEngine(flutterEngine);
    GeneratedPluginRegistrant.registerWith(flutterEngine);

    // 注册文件选择器通道（鸿蒙端原生 DocumentViewPicker）
    const ctx = this.context as common.UIAbilityContext;
    Archive7FilePicker.register(flutterEngine, ctx);
  }
}
