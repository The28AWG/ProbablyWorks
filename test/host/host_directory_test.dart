import 'package:flutter_test/flutter_test.dart';
import 'package:pw_agent/agent/domain/host_directory.dart';

void main() {
  group('HostDirectory.fromWire', () {
    test('сортирует каталоги перед файлами и сохраняет имена с табами', () {
      final wire =
          '@@@\t/work\u0000'
          'F\t1\t0\t0\tb.txt\u0000'
          'D\t1\t0\t1\t.git\u0000'
          'D\t0\t1\t0\tshared\u0000'
          'F\t1\t0\t0\tимя\tс\tтабом\u0000';

      final directory = HostDirectory.fromWire(wire, windows: false);

      expect(directory.path, '/work');
      expect(directory.parent, '/');
      expect(
        [for (final entry in directory.entries) entry.name],
        ['.git', 'shared', 'b.txt', 'имя\tс\tтабом'],
      );
      final shared = directory.entries[1];
      expect(shared.isDirectory, isTrue);
      expect(shared.isLink, isTrue);
      expect(shared.isReadable, isFalse);
      expect(shared.path, '/work/shared');
      expect(directory.entries[2].isHidden, isFalse);
      expect(directory.entries.first.isHidden, isTrue);
    });

    test('поднимается к родителю корня и диска Windows', () {
      expect(HostDirectory.parentOf('/', windows: false), isNull);
      expect(HostDirectory.parentOf('/home/agent', windows: false), '/home');
      expect(HostDirectory.parentOf('/home', windows: false), '/');
      expect(HostDirectory.parentOf('C:/', windows: true), isNull);
      expect(
        HostDirectory.parentOf('C:/Users/agent', windows: true),
        'C:/Users',
      );
      expect(HostDirectory.parentOf('C:/Users', windows: true), 'C:/');
    });

    test('общая папка Windows не поднимается выше ресурса', () {
      expect(HostDirectory.parentOf('//server/share', windows: true), isNull);
      expect(HostDirectory.parentOf('//server/share/', windows: true), isNull);
      expect(
        HostDirectory.parentOf('//server/share/team', windows: true),
        '//server/share',
      );
      expect(
        HostDirectory.parentOf('//server/share/team/sub', windows: true),
        '//server/share/team',
      );
    });

    test('пустой вывод — ошибка, а не пустой каталог', () {
      expect(
        () => HostDirectory.fromWire('', windows: false),
        throwsFormatException,
      );
    });
  });
}
