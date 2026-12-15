import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pushka_app/core/l10n/s.dart';

void main() {
  final he = S(const Locale('he'));
  final en = S(const Locale('en'));

  test('las 4 designaciones fijas salen traducidas', () {
    expect(he.defaultDonationReasons.first, 'במקום שהכי נחוץ');
    expect(en.defaultDonationReasons.length, 4);
  });

  test('lo que se envia es la forma canonica en espanol', () {
    expect(S.canonicalDonationReason('במקום שהכי נחוץ'), 'Donde más se necesite');
    expect(S.canonicalDonationReason('Families in need'), 'Comida para familias');
    expect(S.canonicalDonationReason('Donde más se necesite'), 'Donde más se necesite');
    expect(S.canonicalDonationReason('Algo propio'), 'Algo propio');
    expect(S.canonicalDonationReason('  '), isNull);
    expect(S.canonicalDonationReason(null), isNull);
  });

  test('lo guardado (canonico) se muestra en el idioma del usuario', () {
    expect(he.localizeDonationReason('Donde más se necesite'), 'במקום שהכי נחוץ');
    expect(en.localizeDonationReason('Estudios de Torá'), 'Torah study');
    expect(he.localizeDonationReason('Algo propio'), 'Algo propio');
  });
}
