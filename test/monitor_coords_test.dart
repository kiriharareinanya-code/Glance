/// 多显示器坐标换算的回归测试。
///
/// 这组用例守的是「一切换显示器卡片就乱飞」那个 bug，一共两层：
///
/// 1. **改分辨率/缩放**：Windows 侧和 Flutter 侧的坐标系会差一拍，
///    拿错位的 dpr 换算位置 → 算错 → 存盘固化 → 再也回不去。
///    护栏是 [coordsInSync]：对不上就拒绝换算。
/// 2. **切换显示器**：屏走了又回来，卡片必须回到原位。
///    护栏是 [resolvePlacement] 里"只在临时挪位置、绝不改写锚点"那条。
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:vectra/core/monitor.dart';

MonitorRect m(
        {String id = r'MONITOR\\X\\{g}\\0001',
        String devName = 'DEV-1',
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
      final list = [m(id: r'MONITOR\\A\\{g}\\0001', devName: 'DEV-1')];
      expect(monitorById(list, r'MONITOR\\A\\{g}\\0001')?.id,
          r'MONITOR\\A\\{g}\\0001');
    });

    test('老配置存的是枚举名时也能认出来', () {
      // 老版本存的是 \\.\DISPLAY1，升级后 native 报的是稳定标识。
      // 认不出来 → 卡片被当成"家没了" → 乱迁移。
      final list = [m(id: r'MONITOR\\A\\{g}\\0001', devName: 'DEV-1')];
      expect(monitorById(list, 'DEV-1')?.id, r'MONITOR\\A\\{g}\\0001');
    });

    test('屏被拔掉时返回 null', () {
      final list = [m(id: r'MONITOR\\A\\{g}\\0001', devName: 'DEV-1')];
      expect(monitorById(list, r'MONITOR\\B\\{g}\\0002'), isNull);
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

      final left = anchoredTopLeft(
        monitorOrigin: 0,
        monitorSize: monitorW,
        rel: rel,
        windowOrigin: windowOrigin,
        dpr: dpr,
        cardSize: cardW,
      );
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
        monitorOrigin: 1920,
        monitorSize: 2560,
        rel: rel,
        windowOrigin: -1920,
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
      expect(home!.id, r'MONITOR\\X\\{g}\\0001');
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

  group('resolvePlacement —— 切换显示器后位置要复原', () {
    // 用户报的场景：把显示切到另一块屏，再切回来，卡片必须回到原来的位置。
    //
    // 屏 A：2560x1440 主屏，原点 (0,0)
    // 屏 B：1920x1080 扩展在右边
    // 缩放都是 150%（dpr 1.5）
    final monA = m(id: 'MON-A', devName: 'DEV-A', x: 0, y: 0, w: 2560, h: 1440);
    final monB = m(id: 'MON-B', devName: 'DEV-B', x: 2560, y: 0, w: 1920, h: 1080);
    // 切到"仅在 B 上显示"之后，B 变成唯一的主屏，原点回到 (0,0)
    final monBAlone = m(id: 'MON-B', devName: 'DEV-B', x: 0, y: 0, w: 1920, h: 1080);

    const dpr = 1.5;
    const cardW = 192.0;
    const cardH = 292.0;
    const relX = 0.94375;
    const relY = 0.8479166666666667;
    final anchor = (monitorId: 'MON-A', relX: relX, relY: relY);

    // 2560x1440 上按锚点算出来的位置，后面多处复用
    const wantOnA = (x: 1514.6666666666667, y: 668.0);

    test('两块屏都在时，卡片按锚点钉在 A 上', () {
      final r = resolvePlacement(
        x: 0, // 故意给个错的位置，看它会不会被钉回锚点
        y: 0,
        cardW: cardW,
        cardH: cardH,
        anchor: anchor,
        monitors: [monA, monB],
        lastMonitors: [monA, monB],
        windowX: 0,
        windowY: 0,
        dpr: dpr,
        boundsW: 4480 / dpr,
        boundsH: 1440 / dpr,
      );
      expect(r.x, closeTo(wantOnA.x, 0.01));
      expect(r.y, closeTo(wantOnA.y, 0.01));
      expect(r.newAnchor, isNull, reason: '家还在，锚点不该动');
    });

    test('切到 B 时锚点不能被改写', () {
      // 这是修掉的那个 bug：旧逻辑会在这里把锚点认领成 MON-B，
      // 于是切回 A 时把 B 的相对位置套到 A 上，位置全乱，
      // 而且每切一次误差累积一次。
      final r = resolvePlacement(
        x: wantOnA.x,
        y: wantOnA.y,
        cardW: cardW,
        cardH: cardH,
        anchor: anchor,
        monitors: [monBAlone],
        lastMonitors: [monA, monB],
        windowX: 0,
        windowY: 0,
        dpr: dpr,
        boundsW: 1920 / dpr,
        boundsH: 1080 / dpr,
      );
      expect(r.newAnchor, isNull,
          reason: '屏只是暂时不在，锚点必须原样留着，否则回不去');
    });

    test('切到 B 再切回 A，位置和锚点都复原', () {
      final onA = resolvePlacement(
        x: wantOnA.x,
        y: wantOnA.y,
        cardW: cardW,
        cardH: cardH,
        anchor: anchor,
        monitors: [monA, monB],
        lastMonitors: [monA, monB],
        windowX: 0,
        windowY: 0,
        dpr: dpr,
        boundsW: 4480 / dpr,
        boundsH: 1440 / dpr,
      );

      // 切到"仅 B"：A 消失，窗口改成 B 的尺寸
      final onB = resolvePlacement(
        x: onA.x,
        y: onA.y,
        cardW: cardW,
        cardH: cardH,
        anchor: anchor,
        monitors: [monBAlone],
        lastMonitors: [monA, monB],
        windowX: 0,
        windowY: 0,
        dpr: dpr,
        boundsW: 1920 / dpr,
        boundsH: 1080 / dpr,
      );
      expect(onB.newAnchor, isNull, reason: '切走时不能改写锚点');

      // 切回"仅 A"：A 回来
      final backOnA = resolvePlacement(
        x: onB.x,
        y: onB.y,
        cardW: cardW,
        cardH: cardH,
        anchor: anchor,
        monitors: [monA],
        lastMonitors: [monBAlone],
        windowX: 0,
        windowY: 0,
        dpr: dpr,
        boundsW: 2560 / dpr,
        boundsH: 1440 / dpr,
      );

      expect(backOnA.x, closeTo(wantOnA.x, 0.01), reason: '切回来必须回到原位');
      expect(backOnA.y, closeTo(wantOnA.y, 0.01), reason: '切回来必须回到原位');
      expect(backOnA.newAnchor, isNull);
    });

    test('来回切三次，位置不漂', () {
      // 防的是"每次切一点点、切多了就偏了"这类累积误差。
      var x = wantOnA.x, y = wantOnA.y;
      for (var i = 0; i < 3; i++) {
        final b = resolvePlacement(
          x: x, y: y, cardW: cardW, cardH: cardH, anchor: anchor,
          monitors: [monBAlone], lastMonitors: [monA, monB],
          windowX: 0, windowY: 0, dpr: dpr,
          boundsW: 1920 / dpr, boundsH: 1080 / dpr,
        );
        final a = resolvePlacement(
          x: b.x, y: b.y, cardW: cardW, cardH: cardH, anchor: anchor,
          monitors: [monA], lastMonitors: [monBAlone],
          windowX: 0, windowY: 0, dpr: dpr,
          boundsW: 2560 / dpr, boundsH: 1440 / dpr,
        );
        x = a.x;
        y = a.y;
      }
      expect(x, closeTo(wantOnA.x, 0.01));
      expect(y, closeTo(wantOnA.y, 0.01));
    });


    test('真实场景：2560x1440@150% 与 2800x2000@200% 互切', () {
      // 这是从日志里扒出来的真实配置（2026-10-22 22:44）：
      //
      //   扩展模式：虚拟屏 5360x2000，原点 (-2800,0)
      //             → 2800x2000 在 (0,0)，2560x1440 在 (-2800,0)
      //   切成仅 2800x2000：dpr 从 1.5 变成 2.0
      //
      // 旧代码在这一来一回里"认领"了两次锚点，卡片回不到原位。
      final skg = m(
          id: r'MONITOR\SKG27AA\{g}\0008',
          devName: 'DEV-A',
          x: -2800,
          y: 0,
          w: 2560,
          h: 1440);
      final tab = m(
          id: r'MONITOR\TAB\{g}\0001',
          devName: 'DEV-B',
          x: 0,
          y: 0,
          w: 2800,
          h: 2000);
      final tabAlone = m(
          id: r'MONITOR\TAB\{g}\0001',
          devName: 'DEV-B',
          x: 0,
          y: 0,
          w: 2800,
          h: 2000);
      final skgAlone = m(
          id: r'MONITOR\SKG27AA\{g}\0008',
          devName: 'DEV-A',
          x: 0,
          y: 0,
          w: 2560,
          h: 1440);

      final a = (
        monitorId: r'MONITOR\SKG27AA\{g}\0008',
        relX: relX,
        relY: relY,
      );

      // 扩展模式：窗口原点 -2800，整窗 dpr 1.5
      final ext = resolvePlacement(
        x: wantOnA.x, y: wantOnA.y, cardW: cardW, cardH: cardH, anchor: a,
        monitors: [skg, tab], lastMonitors: [skg, tab],
        windowX: -2800, windowY: 0, dpr: 1.5,
        boundsW: 5360 / 1.5, boundsH: 2000 / 1.5,
      );
      // 屏内相对位置不变，所以不管虚拟屏原点在哪，落点都该一样
      expect(ext.x, closeTo(wantOnA.x, 0.01));
      expect(ext.y, closeTo(wantOnA.y, 0.01));
      expect(ext.newAnchor, isNull);

      // 切成"仅 2800x2000"：dpr 变 2.0，卡片被临时摆到新屏
      final onTab = resolvePlacement(
        x: ext.x, y: ext.y, cardW: cardW, cardH: cardH, anchor: a,
        monitors: [tabAlone], lastMonitors: [skg, tab],
        windowX: 0, windowY: 0, dpr: 2.0,
        boundsW: 2800 / 2.0, boundsH: 2000 / 2.0,
      );
      expect(onTab.newAnchor, isNull, reason: '切走不能改锚点');

      // 切回"仅 2560x1440"
      final back = resolvePlacement(
        x: onTab.x, y: onTab.y, cardW: cardW, cardH: cardH, anchor: a,
        monitors: [skgAlone], lastMonitors: [tabAlone],
        windowX: 0, windowY: 0, dpr: 1.5,
        boundsW: 2560 / 1.5, boundsH: 1440 / 1.5,
      );
      expect(back.x, closeTo(wantOnA.x, 0.01), reason: '切回来必须回到原位');
      expect(back.y, closeTo(wantOnA.y, 0.01), reason: '切回来必须回到原位');
      expect(back.newAnchor, isNull, reason: '全程锚点一次都不该改');
    });

    test('屏不在了也要落在可见范围内（不能丢到屏幕外）', () {
      final r = resolvePlacement(
        x: 0, y: 0, cardW: cardW, cardH: cardH, anchor: anchor,
        monitors: [monBAlone], lastMonitors: [monA, monB],
        windowX: 0, windowY: 0, dpr: dpr,
        boundsW: 1920 / dpr, boundsH: 1080 / dpr,
      );
      expect(r.x, greaterThanOrEqualTo(0));
      expect(r.y, greaterThanOrEqualTo(0));
      expect(r.x, lessThanOrEqualTo(1920 / dpr - cardW + 0.01));
      expect(r.y, lessThanOrEqualTo(1080 / dpr - cardH + 0.01));
      expect(r.newAnchor, isNull, reason: '临时挪位置不等于改家');
    });

    test('老配置的枚举名会升级成稳定标识，位置不动', () {
      // 老配置存的是 \\.\DISPLAY1（现在叫 devName），
      // 升级后 native 报的是稳定标识，兜底匹配上就顺手换掉。
      final legacy = m(
          id: 'MON-A', devName: '\\\\.\\DISPLAY1', x: 0, y: 0, w: 2560, h: 1440);
      final r = resolvePlacement(
        x: 0, y: 0, cardW: cardW, cardH: cardH,
        anchor: (monitorId: '\\\\.\\DISPLAY1', relX: relX, relY: relY),
        monitors: [legacy],
        lastMonitors: [legacy],
        windowX: 0, windowY: 0, dpr: dpr,
        boundsW: 2560 / dpr, boundsH: 1440 / dpr,
      );
      expect(r.newAnchor, isNotNull, reason: '该升级成稳定标识');
      expect(r.newAnchor!.monitorId, 'MON-A');
      expect(r.newAnchor!.relX, relX, reason: '相对位置要原样保留');
      expect(r.x, closeTo(wantOnA.x, 0.01));
    });

    test('从没记过家的卡片按当前位置认领一次', () {
      final r = resolvePlacement(
        x: wantOnA.x, y: wantOnA.y, cardW: cardW, cardH: cardH,
        anchor: (monitorId: null, relX: null, relY: null),
        monitors: [monA],
        lastMonitors: const [],
        windowX: 0, windowY: 0, dpr: dpr,
        boundsW: 2560 / dpr, boundsH: 1440 / dpr,
      );
      expect(r.newAnchor, isNotNull);
      expect(r.newAnchor!.monitorId, 'MON-A');
      expect(r.x, closeTo(wantOnA.x, 0.01), reason: '认领不该挪动位置');
    });

    test('重启后第一次对账（没有上一轮的屏信息）不乱迁', () {
      // 进程刚起时 _lastMonitors 是空的。这时卡片的家如果不在当前屏上，
      // 拿不到旧屏矩形，只能原地不动 —— 绝不能瞎猜一个位置。
      final r = resolvePlacement(
        x: wantOnA.x, y: wantOnA.y, cardW: cardW, cardH: cardH, anchor: anchor,
        monitors: [monBAlone],
        lastMonitors: const [],
        windowX: 0, windowY: 0, dpr: dpr,
        boundsW: 1920 / dpr, boundsH: 1080 / dpr,
      );
      expect(r.newAnchor, isNull);
      // 位置被 clamp 到可见范围内，但锚点保住了，屏回来还能复原
      expect(r.x, lessThanOrEqualTo(1920 / dpr - cardW + 0.01));
    });
  });
}
