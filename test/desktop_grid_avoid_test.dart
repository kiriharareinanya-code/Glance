import 'package:flutter_test/flutter_test.dart';
import 'package:vectra/core/snap.dart' as snap;
import 'package:vectra/model/settings.dart';

void main() {
  group('AppSettings desktop icon & grid defaults', () {
    test('defaults avoidDesktopIcons=true and alignDesktopGrid=false', () {
      final s = AppSettings();
      expect(s.avoidDesktopIcons, isTrue);
      expect(s.alignDesktopGrid, isFalse);

      final parsed = AppSettings.fromJson(const {});
      expect(parsed.avoidDesktopIcons, isTrue);
      expect(parsed.alignDesktopGrid, isFalse);
    });

    test('round-trips avoidDesktopIcons and alignDesktopGrid through JSON', () {
      final s = AppSettings(
        avoidDesktopIcons: false,
        alignDesktopGrid: true,
      );
      final back = AppSettings.fromJson(s.toJson());
      expect(back.avoidDesktopIcons, isFalse);
      expect(back.alignDesktopGrid, isTrue);
    });
  });

  group('snapToDesktopGrid & resolve with desktopGrid', () {
    const grid = snap.DesktopGrid(
      originX: 20,
      originY: 16,
      stepX: 80,
      stepY: 100,
    );

    test('snaps coordinates to nearest desktop grid intersection', () {
      final p1 = snap.snapToDesktopGrid(95, 110, grid);
      expect(p1.x, 100);
      expect(p1.y, 116);

      final p2 = snap.snapToDesktopGrid(210, 260, grid);
      expect(p2.x, 180);
      expect(p2.y, 216);
    });

    test('clamps snapped coordinates inside bounds while staying on grid', () {
      final p = snap.snapToDesktopGrid(
        0,
        950,
        grid,
        minX: 0,
        minY: 0,
        maxX: 500,
        maxY: 700,
      );
      expect(p.x, 20);
      expect(p.y, 616);
    });

    test('snap.resolve snaps to desktopGrid within bounds', () {
      final r = snap.resolve(
        const snap.Rect(175, 220, 200, 150),
        const [],
        bounds: (w: 1920, h: 1080),
        desktopGrid: grid,
      );
      expect(r.x, 180);
      expect(r.y, 216);
    });
  });

  group('findFreeSpot & relocateOffObstacles', () {
    const area = snap.Rect(0, 0, 1000, 700);
    const grid = snap.DesktopGrid(
      originX: 20,
      originY: 20,
      stepX: 80,
      stepY: 100,
    );

    test('findFreeSpot avoids desktop icon obstacles', () {
      final icons = <snap.Rect>[
        const snap.Rect(720, 0, 280, 240),
      ];
      final spot = snap.findFreeSpot(
        const snap.PxRect(220, 180),
        icons,
        area,
      );
      final placed = snap.Rect(spot.x, spot.y, 220, 180);
      for (final icon in icons) {
        final overlap = placed.x < icon.right &&
            placed.right > icon.x &&
            placed.y < icon.bottom &&
            placed.bottom > icon.y;
        expect(overlap, isFalse);
      }
    });

    test('findFreeSpot aligns to desktopGrid when provided', () {
      final icons = <snap.Rect>[
        const snap.Rect(700, 0, 100, 120),
      ];
      final spot = snap.findFreeSpot(
        const snap.PxRect(200, 180),
        icons,
        area,
        desktopGrid: grid,
      );
      expect(((spot.x - grid.originX) % grid.stepX).abs(), lessThan(0.01));
      expect(((spot.y - grid.originY) % grid.stepY).abs(), lessThan(0.01));
    });

    test('relocateOffObstacles returns null when already clear and aligned', () {
      final res = snap.relocateOffObstacles(
        const snap.Rect(300, 200, 200, 180),
        const [snap.Rect(20, 20, 70, 90)],
        area,
      );
      expect(res, isNull);
    });

    test('relocateOffObstacles moves card to nearest free spot when overlapping', () {
      final obstacles = <snap.Rect>[
        const snap.Rect(100, 120, 75, 100),
      ];
      final res = snap.relocateOffObstacles(
        const snap.Rect(90, 110, 200, 180),
        obstacles,
        area,
        desktopGrid: grid,
      );
      expect(res, isNotNull);
      final moved = snap.Rect(res!.x, res.y, 200, 180);
      final overlap = moved.x < obstacles.first.right &&
          moved.right > obstacles.first.x &&
          moved.y < obstacles.first.bottom &&
          moved.bottom > obstacles.first.y;
      expect(overlap, isFalse);
      expect(((res.x - grid.originX) % grid.stepX).abs(), lessThan(0.01));
      expect(((res.y - grid.originY) % grid.stepY).abs(), lessThan(0.01));
    });
  });
}
