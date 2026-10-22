/// 多显示器坐标换算的回归测试。
///
/// 这组用例守的是「一切换显示器卡片就乱飞」那个 bug。
///
/// 根因：改分辨率/缩放的那一刻，**Windows 侧和 Flutter 侧的坐标系会差一拍**。
/// Windows 那边立即生效，Flutter（embedder 维护的 devicePixelRatio）要等
/// 它处理完消息才更新。这时候按任一边去换算卡片位置，另一边对不上，
/// 卡片落到错的地方 —— 而且这一轮的结果会被**存盘固化**，之后再也回不去。
///
/// 所以护栏是：两套坐标系对不上的时候，**拒绝换算**，等它们同步了再来。
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:vectra/core/monitor.dart';

MonitorRect m(
        {String id = 'MONITOR\\X\\{g}\\0001',
        String devName = '\\\\.\\DISPLAY1',
        int x = 0,
        int y = 0,
        int w = 2560,
        int h = 1440}) =>
    (id: id, devName: devName, x: x, y: y, w: w, h: h);

void main() {
  group('coordsInSync —— 坐标系同步判定', () {
    test('两边一致时允许换算', () {
      expect(
        coordsInSync(
          mediaDpr: 1.5,
          nativeDpi: 144,
          mediaWidth: 1706.7,
          mediaHeight: 960.0,
          windowW: 2560,
          windowH: 1440,
        ),
        isTrue,
      );
    });

    test('dpr 不同步时拒绝（Windows 已变、Flutter 未跟上）', () {
      // 这就是实测抓到的那一幕：native 报 144（1.5），
      // 而 MediaQuery 还是旧的 1.0。
      expect(
        coordsInSync(
          mediaDpr: 1.0,
          nativeDpi: 144,
          mediaWidth: 2560.0,
          mediaHeight: 1440.0,
          windowW: 2560,
          windowH: 1440,
        ),
        isFalse,
      );
    });

    test('dpr 反向不同步时同样拒绝（Flutter 已变、native 未跟上）', () {
      expect(
        coordsInSync(
          mediaDpr: 1.5,
          nativeDpi: 96,
          mediaWidth: 1706.7,
          mediaHeight: 960.0,
          windowW: 2560,
          windowH: 1440,
        ),
        isFalse,
      );
    });

    test('窗口尺寸不同步时拒绝（Flutter 还没按新尺寸重画）', () {
      // dpr 对得上，但逻辑尺寸乘 dpr 跟 native 的窗口矩形对不上。
      expect(
        coordsInSync(
          mediaDpr: 1.5,
          nativeDpi: 144,
          mediaWidth: 752.0, // 1128 / 1.5
          mediaHeight: 422.7,
          windowW: 2560,
          windowH: 1440,
        ),
        isFalse,
      );
    });

    test('浮点误差在容差内视为同步', () {
      // 1706.666... 这种除不尽的数不能让判定一直失败，
      // 否则对账永远推不出去，卡片就永远不动了。
      expect(
        coordsInSync(
          mediaDpr: 1.5,
          nativeDpi: 144,
          mediaWidth: 1706.6666666666667,
          mediaHeight: 960.0,
          windowW: 2560,
          windowH: 1440,
        ),
        isTrue,
      );
    });
  });

  group('monitorById —— 显示器匹配', () {
    test('按稳定标识匹配', () {
      final list = [m(id: 'MONITOR\\A\\{g}\\0001', devName: '\\\\.\\DISPLAY1')];
      expect(monitorById(list, 'MONITOR\\A\\{g}\\0001')?.id,
          'MONITOR\\A\\{g}\\0001');
    });

    test('老配置存的是枚举名时也能认出来', () {
      // 老版本存的是 \\.\DISPLAY1，升级后 native 报的是稳定标识。
      // 认不出来 → 卡片被当成"家没了" → 乱迁移。
      final list = [m(id: 'MONITOR\\A\\{g}\\0001', devName: '\\\\.\\DISPLAY1')];
      expect(monitorById(list, '\\\\.\\DISPLAY1')?.id, 'MONITOR\\A\\{g}\\0001');
    });

    test('屏被拔掉时返回 null', () {
      final list = [m(id: 'MONITOR\\A\\{g}\\0001', devName: '\\\\.\\DISPLAY1')];
      expect(monitorById(list, 'MONITOR\\B\\{g}\\0002'), isNull);
      expect(monitorById(list, null), isNull);
      expect(monitorById(list, ''), isNull);
    });
  });

  group('锚点换算 —— 位置与家要能互逆', () {
    test('anchoredTopLeft 是 physicalCenter 的逆运算', () {
      const dpr = 1.5;
      const cardW = 192.0;
      const rel = 0.94375;
      const monitorW = 2560.0;
      const windowOrigin = 0.0;

      // 从家反推左上角
      final left = anchoredTopLeft(
        monitorOrigin: 0,
        monitorSize: monitorW,
        rel: rel,
        windowOrigin: windowOrigin,
        dpr: dpr,
        cardSize: cardW,
      );
      // 再正推回中心，应当回到原来的物理位置
      final center = physicalCenter(windowOrigin, left, cardW, dpr);
      expect(center, closeTo(rel * monitorW, 1e-9));
    });

    test('虚拟屏原点为负（副屏在左边）时仍然自洽', () {
      // 副屏接在主屏左边 → 虚拟屏原点变成 -1920，窗口也跟着挪。
      // 卡片锚在**屏**上而不是窗口原点上，所以位置必须稳住。
      const dpr = 1.5;
      const cardW = 192.0;
      const rel = 0.5;

      final left = anchoredTopLeft(
        monitorOrigin: 1920, // 主屏自己的原点（虚拟屏坐标）
        monitorSize: 2560,
        rel: rel,
        windowOrigin: -1920, // 窗口挪到了虚拟屏原点
        dpr: dpr,
        cardSize: cardW,
      );
      final center = physicalCenter(-1920, left, cardW, dpr);
      expect(center, closeTo(1920 + rel * 2560, 1e-9));
    });
  });

  group('homeOf —— 认领自己的家', () {
    test('中心落在屏内时给出该屏的相对位置', () {
      final list = [m(x: 0, y: 0, w: 2560, h: 1440)];
      final home = homeOf(list, 2416.0, 1221.0);
      expect(home, isNotNull);
      expect(home!.id, 'MONITOR\\X\\{g}\\0001');
      expect(home.relX, closeTo(2416.0 / 2560, 1e-12));
      expect(home.relY, closeTo(1221.0 / 1440, 1e-12));
    });

    test('中心落在屏与屏的缝隙里时返回 null', () {
      final list = [
        m(id: 'A', x: 0, y: 0, w: 2560, h: 1440),
        m(id: 'B', x: 3000, y: 0, w: 1920, h: 1080),
      ];
      expect(homeOf(list, 2800.0, 500.0), isNull);
    });
  });
}
