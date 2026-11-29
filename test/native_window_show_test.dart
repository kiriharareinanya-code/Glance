/// 设置窗口的显示顺序：必须先显示 native 窗口，再挂载内容树。
///
/// 反过来的话入场动画会在窗口还藏着时跑完，用户看不到。
library;

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vectra/native/native_bridge.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('show 在 native 窗口显示之后才把可见性置 true', () async {
    final visible = NativeWindow.visibilityOf(NativeWindow.panel);
    visible.value = false;

    final calls = <String>[];
    var visibleWhenNativeShown = true;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('vectra/native'),
            (call) async {
      calls.add(call.method);
      if (call.method == 'windowShow') {
        visibleWhenNativeShown = visible.value;
      }
      return null;
    });
    addTearDown(() => TestDefaultBinaryMessengerBinding
        .instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('vectra/native'), null));

    await NativeWindow.panel.show();

    expect(calls, ['windowShow']);
    expect(visibleWhenNativeShown, isFalse,
        reason: 'native 显示时内容树还不该挂载');
    expect(visible.value, isTrue);

    await NativeWindow.panel.hide();
    expect(visible.value, isFalse);
  });

  test('收到原生 windowHidden 时同步将对应窗口可见性置 false', () async {
    final visible = NativeWindow.visibilityOf(NativeWindow.panel);
    visible.value = true;

    await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .handlePlatformMessage(
      'vectra/native',
      const StandardMethodCodec()
          .encodeMethodCall(const MethodCall('windowHidden', 'panel')),
      (_) {},
    );

    expect(visible.value, isFalse);
  });
}
