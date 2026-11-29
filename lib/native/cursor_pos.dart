/// 同步读取当前鼠标光标在虚拟屏物理像素坐标系中的位置。
///
/// 拖拽独立磁贴小窗时窗口自身也在同步移动，不能直接使用相对小窗的
/// `localPosition`（窗口一动坐标系就跟着漂移）；通过 Win32 `GetCursorPos`
/// 直接读取屏幕绝对物理坐标，可彻底避免拖拽抖动。
library;

import 'dart:ffi';
import 'dart:io' show Platform;

final class _WinPoint extends Struct {
  @Int32()
  external int x;

  @Int32()
  external int y;
}

typedef _GetCursorPosNative = Int32 Function(Pointer<_WinPoint> lpPoint);
typedef _GetCursorPosDart = int Function(Pointer<_WinPoint> lpPoint);
typedef _LocalAllocNative = Pointer<Void> Function(Uint32 flags, IntPtr bytes);
typedef _LocalAllocDart = Pointer<Void> Function(int flags, int bytes);

_GetCursorPosDart? _getCursorPosFn;
Pointer<_WinPoint>? _sharedPoint;
bool _initAttempted = false;

void _ensureInit() {
  if (_initAttempted) return;
  _initAttempted = true;
  if (!Platform.isWindows) return;
  try {
    final kernel32 = DynamicLibrary.open('kernel32.dll');
    final localAlloc = kernel32.lookupFunction<_LocalAllocNative, _LocalAllocDart>(
      'LocalAlloc',
    );
    final ptr = localAlloc(0x0040, sizeOf<_WinPoint>()).cast<_WinPoint>();
    if (ptr == nullptr) return;
    final user32 = DynamicLibrary.open('user32.dll');
    _getCursorPosFn = user32.lookupFunction<_GetCursorPosNative, _GetCursorPosDart>(
      'GetCursorPos',
    );
    _sharedPoint = ptr;
  } catch (_) {
    _getCursorPosFn = null;
    _sharedPoint = null;
  }
}

/// 返回当前系统光标的虚拟屏物理坐标；非 Windows 或调用失败返回 null。
({int x, int y})? getCursorPos() {
  _ensureInit();
  final fn = _getCursorPosFn;
  final pt = _sharedPoint;
  if (fn == null || pt == null) return null;
  if (fn(pt) == 0) return null;
  return (x: pt.ref.x, y: pt.ref.y);
}
