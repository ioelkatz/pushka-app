import 'package:flutter_test/flutter_test.dart';
import 'package:pushka_app/core/l10n/s.dart';
import 'package:flutter/widgets.dart';
import 'package:pushka_app/features/settings/presentation/card_brand_box.dart';

void main() {
  group('cardDisplayBrand', () {
    test('Apple Pay guardado se muestra como Apple Pay, no como la tarjeta', () {
      expect(cardDisplayBrand({'brand': 'visa', 'wallet': 'apple_pay'}), 'apple_pay');
      expect(cardBrandLabel('apple_pay'), 'Apple Pay');
    });

    test('tarjeta normal conserva su marca', () {
      expect(cardDisplayBrand({'brand': 'Visa', 'wallet': null}), 'visa');
      expect(cardDisplayBrand({'brand': 'mastercard'}), 'mastercard');
      expect(cardDisplayBrand({}), 'card');
    });
  });

  test('textos de Apple Pay existen en los 4 idiomas', () {
    for (final l in S.supportedLocales) {
      final tr = S(l);
      for (final t in [
        tr.addApplePay,
        tr.applePaySaved,
        tr.applePayRecurringDescription,
        tr.applePayRecurringLabel,
        tr.applePayBillingAgreement,
      ]) {
        expect(t.trim(), isNotEmpty, reason: 'locale $l');
      }
    }
    expect(S(const Locale('es')).addApplePay, 'Agregar Apple Pay');
  });
}
