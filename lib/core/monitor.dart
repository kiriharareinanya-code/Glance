/// 多显示器的坐标换算。
///
/// 这里只有纯函数，没有任何 IO —— 多显示器的问题几乎没法靠手点复现
/// （得真去插拔屏、改排列、改缩放），所以规则必须能单独测。
///
/// 三套坐标要分清楚：
///   - **显示器矩形**：虚拟屏物理像素，原点是虚拟屏左上角，可能为负
///     （副屏摆在主屏左边/上面时）。native 的 EnumDisplayMonitors 给的就是这个。
///   - **窗口坐标**：磁贴窗口覆盖整个虚拟屏，卡片的 x/y 是相对窗口左上角的
///     **逻辑**像素（除过 devicePixelRatio）。
///   - **屏内相对位置**：卡片中心落在某块屏里的百分比 0~1。卡片"记住自己在
///     哪块屏的哪个位置"靠的就是它。
///
/// 为什么要有"屏内相对位置"这一层：卡片存的是窗口坐标，而窗口原点就是**虚拟屏
/// 原点**——它会动。在主屏左边接一块 1920 宽的屏，虚拟屏原点从 0 变成 -1920，
/// 于是所有存下来的窗口坐标一夜之间都指向了左边 1920 像素的地方，桌面上看到的
/// 就是"卡片整体错位"。显示器矩形本身不会因此改变（主屏还在 0,0），所以把卡片
/// 锚在**屏**上而不是锚在窗口原点上，才是稳的。
library;

/// 一块显示器：稳定标识 + 虚拟屏物理像素矩形。
///
/// [id] 是**稳定标识**（EDID 派生的 DeviceID，如
/// `MONITOR\SKG27AA\{...}\0008`），跟着物理屏走。
/// 不能用 `\.\DISPLAY1` 这种名字——那是 Windows 的**枚举序号**，
/// 插拔显示器、接虚拟屏、改显示设置都会让 Windows 重新编号，
/// 于是同一个名字可能指向另一块物理屏。卡片锚在名字上就认错家，
/// 表现就是"切一下显示器卡片就乱飞"。
///
/// [devName] 是那个枚举名（`\.\DISPLAY1`），只用于兼容老配置：
/// 老版本存的是它，升级后要能把老存档认出来。
typedef MonitorRect = ({
  String id,
  String devName,
  int x,
  int y,
  int w,
  int h,
});

/// 包含点 (x, y) 的那块屏；点不在任何屏上（比如落在屏与屏之间的空隙）返回 null。
MonitorRect? monitorAt(List<MonitorRect> monitors, double x, double y) {
  for (final m in monitors) {
    if (x >= m.x && x < m.x + m.w && y >= m.y && y < m.y + m.h) return m;
  }
  return null;
}

/// 按标识找屏。id 为 null（老数据没记过家）或那块屏已经被拔掉时返回 null。
///
/// 认不出来时按 [MonitorRect.devName] 再试一次：老配置存的是
/// `\.\DISPLAY1` 这种枚举名，升级后 native 报的是稳定标识，
/// 直接按 id 匹配会全部落空 → 卡片被当成"家没了"而乱迁移。
MonitorRect? monitorById(List<MonitorRect> monitors, String? id) {
  if (id == null || id.isEmpty) return null;
  for (final m in monitors) {
    if (m.id == id) return m;
  }
  for (final m in monitors) {
    if (m.devName == id) return m;
  }
  return null;
}

/// 离点 (cx, cy) 最近的屏，按屏中心的距离算。用于"卡片原来那块屏被拔了，
/// 往哪搬"。显示器列表为空时返回 null。
MonitorRect? nearestMonitor(
    List<MonitorRect> monitors, double cx, double cy) {
  MonitorRect? best;
  var bestD = double.infinity;
  for (final m in monitors) {
    final mcx = m.x + m.w / 2.0;
    final mcy = m.y + m.h / 2.0;
    final d = (mcx - cx) * (mcx - cx) + (mcy - cy) * (mcy - cy);
    if (d < bestD) {
      bestD = d;
      best = m;
    }
  }
  return best;
}

/// 卡片中心在虚拟屏里的物理坐标。
///
/// [windowOrigin] 是磁贴窗口在虚拟屏里的原点（物理像素），[topLeft] 是卡片
/// 在窗口内的逻辑坐标，[cardSize] 是卡片逻辑尺寸。
double physicalCenter(
        double windowOrigin, double topLeft, double cardSize, double dpr) =>
    windowOrigin + (topLeft + cardSize / 2) * dpr;

/// 由"家"（屏 + 屏内相对位置）反算卡片左上角应该在的窗口逻辑坐标。
///
/// 与 [physicalCenter] 互为逆运算：屏没动过时算回来的就是原值。
double anchoredTopLeft({
  required double monitorOrigin,
  required double monitorSize,
  required double rel,
  required double windowOrigin,
  required double dpr,
  required double cardSize,
}) =>
    (monitorOrigin + rel * monitorSize - windowOrigin) / dpr - cardSize / 2;

/// 卡片中心所在的屏，以及它在那块屏里的相对位置——也就是要存进卡片的那份"家"。
/// 中心不在任何屏上时返回 null（这种卡片交给夹回可视区那步处理）。
({String id, double relX, double relY})? homeOf(
    List<MonitorRect> monitors, double physCX, double physCY) {
  final m = monitorAt(monitors, physCX, physCY);
  if (m == null) return null;
  return (
    id: m.id,
    relX: (physCX - m.x) / m.w,
    relY: (physCY - m.y) / m.h,
  );
}

/// 判定"卡片当前位置和它记录的家还对不对得上"的容差（逻辑像素）。
///
/// 不能用 == 比：相对位置是除出来的小数，再乘回去有浮点误差（约 1e-10 像素）。
/// 用 == 的话每次启动都会判定成"要重摆"，于是每次启动都存一次盘、日志里天天
/// 有一行"卡片已重摆"——真出问题时反而看不出来。
const double kAnchorEpsilon = 0.5;

/// 判定「两套坐标系是否已经同步」，也就是能不能安全地换算卡片位置。
///
/// 这是「一切换显示器卡片就乱飞」的护栏，必须能单独测。
///
/// 两套坐标系：
///   - **Flutter 侧**：`MediaQuery.devicePixelRatio` + 逻辑尺寸。
///     embedder 自己维护，改分辨率/缩放的那一刻要等它处理完消息才更新。
///   - **Windows 侧**：窗口的 DPI + 物理矩形。Windows 那边是**立即**生效的。
///
/// 两者会**差一拍**：Windows 已经变了，Flutter 还没跟上。
/// 这时候按任一边去换算，另一边对不上 → 卡片落到错的地方，
/// 而且这一轮的结果会被存盘固化，之后再也回不去。
///
/// 所以口径必须统一：对不上就**放弃这一轮**，等 [didChangeMetrics] 到了再来。
///
/// 返回 true 表示可以换算。
bool coordsInSync({
  required double mediaDpr,
  required int nativeDpi,
  required double mediaWidth,
  required double mediaHeight,
  required int windowW,
  required int windowH,
}) {
  // dpr 对不上：Flutter 还没跟上。
  //
  // 这一条在实践中很少触发（两边都取显示器 DPI，同源），但保留着当保险：
  // 万一哪天 Windows 在"改缩放"和"改分辨率"之间给出不同的中间态，
  // 这里就是拦住"用错 dpr 换算并把结果存盘"的那道闸。
  if (((nativeDpi / 96.0) - mediaDpr).abs() > 0.01) return false;
  // 窗口尺寸对不上：Flutter 还没按新尺寸重画。
  //
  // **这条才是常态触发的那道闸**。Windows 改完显示模式后窗口矩形立刻
  // 就变了，而 Flutter 的布局要等下一帧才跟上，中间那几十毫秒里
  // MediaQuery 还是旧尺寸。这时候换算出来的位置是错的，而且会被存盘固化。
  //
  // MediaQuery 报的是逻辑尺寸，乘 dpr 才是物理尺寸。
  final physW = mediaWidth * mediaDpr;
  final physH = mediaHeight * mediaDpr;
  if ((physW - windowW).abs() > 1.5) return false;
  if ((physH - windowH).abs() > 1.5) return false;
  return true;
}

/// 一张卡的锚点：它属于哪块屏、在屏里的相对位置。
///
/// [monitorId] 为 null 表示"从没记过家"（老配置，或者加卡时还没对过账）。
typedef CardAnchor = ({String? monitorId, double? relX, double? relY});

/// 一次对账算出来的结果。
typedef Placement = ({
  double x,
  double y,
  /// 锚点要不要改；null 表示保持不变。
  ///
  /// **只有两种情况会给出非 null**：老配置的枚举名要升级成稳定标识、
  /// 或者从没记过家的卡片要认领一次。屏的来去**不会**改写锚点。
  CardAnchor? newAnchor,
});

/// 对一张卡做对账：算出它现在该在哪，以及锚点要不要改。
///
/// 抽成纯函数是因为这里出过两次 bug（dpr 不同步、切屏改写锚点），
/// 而这两种病都没法靠手点复现 —— 得真去插拔屏、改分辨率。
///
/// 四种情况：
///   1. **家还在** → 按屏内相对位置钉回去。这是"换分辨率/换缩放后位置不错乱"的正解。
///   2. **老配置的 id 是枚举名**（`\.\DISPLAY1`）→ 顺手升级成稳定标识，位置不动。
///   3. **家暂时不在了**（屏被拔掉、Win+P 切到别的屏）→ 只把卡片**临时**挪到
///      最近的现存屏上，**绝不改写锚点**。屏回来时才能按原位置恢复。
///   4. **从没记过家** → 按当前位置认领一块屏，只发生一次。
///
/// 第 3 条是这条链路上最容易写错的地方：如果"临时挪一下"的同时把锚点也改了，
/// 卡片就永久认了新家，切回来再也回不到原位 —— 而且每切一次误差累积一次。
Placement resolvePlacement({
  required double x,
  required double y,
  required double cardW,
  required double cardH,
  required CardAnchor anchor,
  required List<MonitorRect> monitors,
  required List<MonitorRect> lastMonitors,
  required double windowX,
  required double windowY,
  required double dpr,
  required double boundsW,
  required double boundsH,
}) {
  var nx = x, ny = y;
  CardAnchor? newAnchor;
  final home = monitorById(monitors, anchor.monitorId);

  if (home != null) {
    // 情况 1 / 2：家还在。
    if (anchor.monitorId != home.id) {
      // 老配置存的是枚举名，兜底匹配上了。顺手升级成稳定标识，
      // 相对位置原样保留（枚举名随时可能被 Windows 重编号，靠它匹配不可靠）。
      newAnchor = (
        monitorId: home.id,
        relX: anchor.relX,
        relY: anchor.relY,
      );
    }
    nx = anchoredTopLeft(
      monitorOrigin: home.x.toDouble(),
      monitorSize: home.w.toDouble(),
      rel: anchor.relX ?? 0.5,
      windowOrigin: windowX,
      dpr: dpr,
      cardSize: cardW,
    );
    ny = anchoredTopLeft(
      monitorOrigin: home.y.toDouble(),
      monitorSize: home.h.toDouble(),
      rel: anchor.relY ?? 0.5,
      windowOrigin: windowY,
      dpr: dpr,
      cardSize: cardH,
    );
  } else if (anchor.monitorId == null) {
    // 情况 4：从没记过家。按当前位置认领，位置不动。
    final h = homeOf(
      monitors,
      physicalCenter(windowX, nx, cardW, dpr),
      physicalCenter(windowY, ny, cardH, dpr),
    );
    if (h != null) {
      newAnchor = (monitorId: h.id, relX: h.relX, relY: h.relY);
    }
  } else {
    // 情况 3：家暂时不在了。
    //
    // **锚点一个字都不动**，只把卡片临时摆到最近的现存屏上，
    // 保持它在原来那块屏里的相对位置。等那块屏回来，情况 1 会按原锚点恢复。
    //
    // 挪的时候用上一次的屏矩形（lastMonitors）来算相对位置，而不是用
    // 卡片当前的窗口坐标反推：卡片当前坐标可能已经被上一轮 clamp 过，
    // 拿它反推会得到偏掉的相对位置。
    final old = monitorById(lastMonitors, anchor.monitorId);
    if (old != null && old.w > 0 && old.h > 0) {
      final target = nearestMonitor(
          monitors, old.x + old.w / 2.0, old.y + old.h / 2.0);
      if (target != null) {
        nx = anchoredTopLeft(
          monitorOrigin: target.x.toDouble(),
          monitorSize: target.w.toDouble(),
          rel: anchor.relX ?? 0.5,
          windowOrigin: windowX,
          dpr: dpr,
          cardSize: cardW,
        );
        ny = anchoredTopLeft(
          monitorOrigin: target.y.toDouble(),
          monitorSize: target.h.toDouble(),
          rel: anchor.relY ?? 0.5,
          windowOrigin: windowY,
          dpr: dpr,
          cardSize: cardH,
        );
      }
    }
    // 连 lastMonitors 里都没有（重启后第一次对账，内存里没上一轮的屏）：
    // 位置保持不动，交给下面的 clamp 兜住，别乱迁。
  }

  // 夹回可视区：换分辨率、屏变少、网格变大都可能把卡片挤出去，
  // 而完全看不见的卡片也就点不到、拖不回来。
  nx = nx.clamp(0.0, (boundsW - cardW) < 0 ? 0.0 : boundsW - cardW);
  ny = ny.clamp(0.0, (boundsH - cardH) < 0 ? 0.0 : boundsH - cardH);

  return (x: nx, y: ny, newAnchor: newAnchor);
}
