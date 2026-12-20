import 'package:flutter_test/flutter_test.dart';
import 'package:enosis/features/copo/data/copo_number_format.dart';

void main() {
  test('rounds half away from zero like Excel', () {
    expect(2.135.fixed2, '2.14');
    expect(2.675.fixed2, '2.68');
    expect(2.145.fixed2, '2.15');
    expect(2.14496.fixed2, '2.14');
    expect(0.0.fixed2, '0.00');
    expect(2.14496.roundHalfUp(10), 2.14496);
  });

  test('PO formula from the workbook: sum(level x CO) / sum(level)', () {
    const finals = [2.152314814814815, 2.257407407407407, 1.9236111111111112, 2.026851851851852, 2.364351851851852];
    const levels = [1, 3, 3, 3, 3];
    var num = 0.0;
    for (var i = 0; i < 5; i++) {
      num += levels[i] * finals[i];
    }
    expect((num / 13).fixed2, '2.14');
  });
}
