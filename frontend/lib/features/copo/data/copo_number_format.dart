/// Number formatting used across the CO-PO module.
///
/// Excel rounds "half away from zero" on the 15-digit decimal value, while
/// Dart's `toStringAsFixed` rounds the exact binary value (so 2.145 can print
/// as 2.14 or 2.135 as 2.13). Using these helpers everywhere keeps the app,
/// the PDF and the Excel export identical to the faculty's own workbook.
extension CopoDoubleFormat on double {
  /// Rounds to [places] decimals, half away from zero (Excel behaviour).
  double roundHalfUp(int places) {
    if (isNaN || isInfinite) return this;
    var f = 1.0;
    for (var i = 0; i < places; i++) {
      f *= 10;
    }
    // Normalise binary noise first (15 significant digits, like Excel).
    final cleaned = double.parse(toStringAsPrecision(15)) * f;
    final r = (cleaned.abs() + 1e-9).floorToDouble();
    final frac = cleaned.abs() + 1e-9 - r;
    final up = frac >= 0.5 ? r + 1 : r;
    return (cleaned < 0 ? -up : up) / f;
  }

  /// Two-decimal text as shown in the workbook (e.g. 2.15).
  String get fixed2 => roundHalfUp(2).toStringAsFixed(2);
}
