import 'dart:convert';
import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:enosis/features/copo/data/copo_spreadsheet_service.dart';
import 'package:enosis/features/copo/presentation/widgets/copo_matrix_grid.dart';

Uint8List _csv(String text) => Uint8List.fromList(utf8.encode(text));

void main() {
  group('Marks sheet: questions, max marks and COs are read from the sheet', () {
    test('headings with CO and max marks are understood', () {
      final r = CopoSpreadsheetService.parseFileBytes(
          _csv('Sr.No,Roll No,Student Name,Q1 (CO2 | Max 8),Q2 (CO1) (6),Q3 [CO3] /10,Q4\n'
              '1,A1,Asha,5,4,9,1\n'
              '2,A2,Ravi,6,3,7,2\n'),
          'mse.csv');
      expect(r.errors, isEmpty);
      expect(r.detectedQuestions, ['Q1', 'Q2', 'Q3', 'Q4']);
      expect(r.questionInfo['Q1']!.coTag, 'CO2');
      expect(r.questionInfo['Q1']!.maxMarks, 8);
      expect(r.questionInfo['Q2']!.coTag, 'CO1');
      expect(r.questionInfo['Q2']!.maxMarks, 6);
      expect(r.questionInfo['Q3']!.maxMarks, 10);
      expect(r.questionInfo['Q4']!.coTag, isNull);
      expect(r.questionInfo['Q4']!.maxMarks, isNull);
    });

    test('"Max Marks" and "CO" rows under the heading are used and not read as students', () {
      final r = CopoSpreadsheetService.parseFileBytes(
          _csv('Roll No,Student Name,Q1,Q2,Q3\n'
              'Max Marks,,5,5,10\n'
              'CO,,CO1,CO2,CO3\n'
              'A1,Asha,4,3,9\n'),
          'ese.csv');
      expect(r.rows.length, 1);
      expect(r.questionInfo['Q3']!.maxMarks, 10);
      expect(r.questionInfo['Q2']!.coTag, 'CO2');
    });

    test('a sheet with more questions than the default four is accepted as it is', () {
      final heads = [for (int i = 1; i <= 10; i++) 'Q$i (CO${(i % 5) + 1} | Max 8)'].join(',');
      final r = CopoSpreadsheetService.parseFileBytes(
          _csv('Roll No,Student Name,$heads\nA1,Asha,${List.filled(10, 4).join(',')}\n'), 'ese10.csv');
      expect(r.detectedQuestions.length, 10);
      expect(CopoSpreadsheetService.checkQuestionMarks(r, [], [], 'ESE'), isEmpty);
    });
  });

  group('CO-PO matrix fill handle', () {
    test('fill copies the selected value downwards, upwards and sideways', () {
      final m = List.generate(5, (_) => List.filled(14, 0));
      m[1][2] = 3;
      final down = CopoMatrixGrid.fill(m, 1, 2, 3, 2);
      expect(down, [(2, 2), (3, 2)]);
      expect(m.map((r) => r[2]).toList(), [0, 3, 3, 3, 0]);
      CopoMatrixGrid.fill(m, 1, 2, 0, 2);
      expect(m[0][2], 3);
      CopoMatrixGrid.fill(m, 1, 2, 1, 5);
      expect(m[1].sublist(2, 6), [3, 3, 3, 3]);
    });

    test('fill never goes outside the matrix', () {
      final m = List.generate(3, (_) => List.filled(14, 0));
      m[0][0] = 2;
      CopoMatrixGrid.fill(m, 0, 0, 99, 0);
      expect(m.map((r) => r[0]).toList(), [2, 2, 2]);
    });

    testWidgets('type a number in a cell, then drag the + handle down', (tester) async {
      final m = List.generate(5, (_) => List.filled(14, 0));
      var changes = 0;
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: CopoMatrixGrid(
              matrix: m,
              coCount: 5,
              columnNames: [for (int i = 1; i <= 12; i++) 'PO$i', 'PSO1', 'PSO2'],
              onChanged: () => changes++,
            ),
          ),
        ),
      ));
      await tester.tap(find.byKey(const Key('matrix_cell_0_3')));
      await tester.pump();
      await tester.enterText(find.byType(TextField), '2');
      await tester.pump();
      expect(m[0][3], 2);

      // two cells down (each row is 38 px high)
      await tester.drag(find.byKey(const Key('matrix_fill_handle')), const Offset(0, 76));
      await tester.pump();
      expect(m[1][3], 2);
      expect(m[2][3], 2);
      expect(m[3][3], 0);
      expect(changes, greaterThanOrEqualTo(2));
    });

    testWidgets('click + / - and quick chips change the selected cell', (tester) async {
      final m = List.generate(5, (_) => List.filled(14, 0));
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: CopoMatrixGrid(
              matrix: m,
              coCount: 5,
              columnNames: [for (int i = 1; i <= 12; i++) 'PO$i', 'PSO1', 'PSO2'],
              onChanged: () {},
            ),
          ),
        ),
      ));
      await tester.tap(find.byKey(const Key('matrix_cell_1_2')));
      await tester.pump();
      await tester.tap(find.byKey(const Key('matrix_plus')));
      await tester.pump();
      await tester.tap(find.byKey(const Key('matrix_plus')));
      await tester.pump();
      expect(m[1][2], 2);
      await tester.tap(find.byKey(const Key('matrix_minus')));
      await tester.pump();
      expect(m[1][2], 1);
      await tester.tap(find.byKey(const Key('matrix_set_3')));
      await tester.pump();
      expect(m[1][2], 3);
      // + stops at 3
      expect(tester.widget<IconButton>(find.byKey(const Key('matrix_plus'))).onPressed, isNull);
      await tester.tap(find.byKey(const Key('matrix_set_0')));
      await tester.pump();
      expect(m[1][2], 0);
    });
  });
}
