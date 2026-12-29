"""One customer's hold supplies both the reservation identity and the price."""
import unittest

from jsonschema import Draft202012Validator, FormatChecker

from validate_openapi import load_contract


class ReservationContractTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.document = load_contract()
        paths = cls.document['paths']
        cls.create = paths['/facilities/{facilityID}/reservations']['post']
        cls.cancel = paths['/facilities/{facilityID}/inventory-holds/{holdID}/cancel']['post']

    def validator(self, schema):
        return Draft202012Validator({'components': self.document['components'], **schema},
                                    format_checker=FormatChecker())

    def test_both_mutations_require_a_customer_session_origin_and_csrf_token(self):
        for operation, success in [(self.create, '200'), (self.cancel, '204')]:
            self.assertEqual(operation['security'], [{'CustomerSession': []}])
            expected = {'facilityID': 'path', 'Origin': 'header', 'X-Sauna-CSRF': 'header'}
            if operation is self.cancel:
                expected['holdID'] = 'path'
            fields = operation['parameters']
            self.assertEqual({p['name']: p['in'] for p in fields}, expected)
            self.assertTrue(all(p['required'] for p in fields))
            schemas = {p['name']: p['schema'] for p in fields}
            self.assertEqual(schemas['Origin']['enum'], ['http://localhost:5173'])
            self.assertEqual(schemas['X-Sauna-CSRF'], {'type': 'string', 'minLength': 43, 'maxLength': 43})
            for field in fields:
                if field['in'] == 'path':
                    self.assertEqual(field['schema'], {'type': 'string', 'format': 'uuid'})
            responses = operation['responses']
            self.assertEqual(set(responses), {success, '400', '401', '403', '404', '409', '413', '429', '503'})
            conflict = self.validator(responses['409']['content']['application/problem+json']['schema'])
            problem = {'type': 'about:blank', 'title': 'Conflict', 'status': 409}
            conflict.validate(problem)
            self.assertFalse(conflict.is_valid({**problem, 'detail': 'private'}))

    def test_creation_accepts_only_the_hold_identifier_and_cancellation_has_no_body(self):
        self.assertNotIn('requestBody', self.cancel)
        self.assertNotIn('content', self.cancel['responses']['204'])
        request = self.create['requestBody']
        self.assertTrue(request['required'])
        validator = self.validator(request['content']['application/json']['schema'])
        valid = {'holdID': '00000000-0000-4000-8000-000000000001'}
        validator.validate(valid)
        for invalid in ({}, {'holdID': 'invalid'}, {'holdID': None}, [valid], None):
            self.assertFalse(validator.is_valid(invalid))
        for extra in ['facilityID', 'quoteID', 'userID', 'reservationID', 'status', 'paymentStatus',
                      'expiresAt', 'items', 'currency', 'totalMinor']:
            self.assertFalse(validator.is_valid({**valid, extra: '1'}), extra)

    def test_success_preserves_exact_amount_and_separate_pending_and_unpaid_states(self):
        response = self.create['responses']['200']
        validator = self.validator(response['content']['application/json']['schema'])
        valid = {'facilityID': '00000000-0000-4000-8000-000000000001',
                 'holdID': '00000000-0000-4000-8000-000000000002',
                 'reservationID': '00000000-0000-4000-8000-000000000003',
                 'status': 'pending_payment', 'paymentStatus': 'not_started',
                 'expiresAt': '2032-01-01T00:10:50Z', 'currency': 'JPY', 'totalMinor': str(2**63 - 1)}
        validator.validate(valid)
        for key in valid:
            self.assertFalse(validator.is_valid({k: v for k, v in valid.items() if k != key}))
            self.assertFalse(validator.is_valid({**valid, key: 'invalid'}))
        for invalid in [{'status': 'confirmed'}, {'paymentStatus': 'paid'}, {'currency': 'jpy'},
                        {'totalMinor': 200}, {'totalMinor': '-1'}, {'totalMinor': '01'}, {'userID': 'private'}]:
            self.assertFalse(validator.is_valid({**valid, **invalid}), invalid)

    def test_customer_reads_require_a_narrow_scope_and_an_owned_session(self):
        route = '/facilities/{facilityID}/reservations'
        for suffix, extra in [('', {'before', 'limit'}), ('/{reservationID}', {'reservationID'})]:
            operation = self.document['paths'][route + suffix]['get']
            self.assertNotIn('requestBody', operation)
            self.assertEqual(operation['security'], [{'CustomerSession': []}])
            params = {param['name']: param for param in operation['parameters']}
            self.assertEqual(set(params), {'Origin', 'facilityID', 'scope'} | extra)
            self.assertTrue(params['scope']['required'])
            self.assertEqual(params['scope']['schema']['enum'], ['before_checkout', 'history'])
            self.assertEqual(params['Origin']['schema']['enum'], ['http://localhost:5173'])
            self.assertIn('404', operation['responses'])
            if not suffix:
                self.assertEqual(params['before']['schema']['format'], 'uuid')
                self.assertEqual(params['limit']['schema'], {
                    'type': 'integer', 'minimum': 1, 'maximum': 20, 'default': 10})

    def test_before_checkout_responses_never_expose_payment_or_owner_identifiers(self):
        def response(name):
            return self.validator({'$ref': '#/components/schemas/' + name})
        page, detail = response('ReservationPage'), response('ReservationDetail')
        identifier = '00000000-0000-4000-8000-000000000001'
        summary = dict(reservationID=identifier, facilityID=identifier, holdID=identifier,
                       status='pending_payment', paymentStatus='not_started',
                       createdAt='2032-01-01T00:00:00Z', expiresAt='2032-01-01T00:15:00Z',
                       currency='JPY', totalMinor='9007199254740993')
        line = dict(productID=identifier, productName='Sauna', startsAt='2032-02-01T12:00:00Z',
                    endsAt='2032-02-01T13:00:00Z', quantity=1, unitPriceMinor=summary['totalMinor'],
                    totalMinor=summary['totalMinor'])
        page.validate({'reservations': []})
        for status in ('pending_payment', 'cancelled', 'expired'):
            item = dict(summary, status=status)
            page.validate({'reservations': [item], 'nextBefore': identifier})
            detail.validate({'reservation': item, 'items': [line]})
        for patch in [dict(status='confirmed'), dict(paymentStatus='paid'), dict(userID=identifier),
                      dict(sessionID=identifier), dict(paymentID=identifier), dict(totalMinor=1)]:
            invalid = {**summary, **patch}
            self.assertFalse(page.is_valid({'reservations': [invalid]}))
            self.assertFalse(detail.is_valid({'reservation': invalid, 'items': [line]}))
        self.assertFalse(page.is_valid({'reservations': [summary] * 21}))
        for lines in [[], [line] * 17, [dict(line, quantity=0)], [dict(line, unitPriceMinor=1)]]:
            self.assertFalse(detail.is_valid({'reservation': summary, 'items': lines}))

    def test_history_is_distinct_from_the_earlier_scope_and_hides_payment_identifiers(self):
        def success(route):
            operation = self.document['paths']['/facilities/{facilityID}/reservations' + route]['get']
            return self.validator(operation['responses']['200']['content']['application/json']['schema'])
        page, detail = success(''), success('/{reservationID}')
        identifier = '00000000-0000-4000-8000-000000000001'
        entry = dict(reservationID=identifier, facilityID=identifier, holdID=identifier, status='confirmed',
                     paymentStatus='paid', refundStatus='none', needsReview=False, actions=['preview_cancellation'],
                     createdAt='2032-01-01T00:00:00Z', expiresAt='2032-01-01T00:15:00Z',
                     currency='JPY', totalMinor=str(2**63 - 1))
        line = dict(productID=identifier, productName='Sauna', startsAt='2032-02-01T12:00:00Z',
                    endsAt='2032-02-01T13:00:00Z', quantity=1, unitPriceMinor=entry['totalMinor'],
                    totalMinor=entry['totalMinor'])
        # An empty page must match exactly one of the two response shapes.
        for empty in ({'reservations': []}, {'scope': 'history', 'reservations': []}):
            page.validate(empty)
        page.validate({'scope': 'history', 'reservations': [entry] * 20, 'nextBefore': identifier})
        page.validate({'scope': 'history', 'reservations': [dict(entry, cancelledBy='facility')]})
        detail.validate({'scope': 'history', 'reservation': entry, 'items': [line]})
        self.assertFalse(page.is_valid({'reservations': [entry]}))
        self.assertFalse(detail.is_valid({'reservation': entry, 'items': [line]}))
        self.assertFalse(page.is_valid({'scope': 'history', 'reservations': [entry] * 21}))
        for key in entry:
            self.assertFalse(page.is_valid({'scope': 'history', 'reservations': [
                {k: v for k, v in entry.items() if k != key}]}), key)
        for patch in [dict(userID=identifier), dict(paymentID='pi_test'), dict(sessionID='cs_test'),
                      dict(refundID='re_test'), dict(cancelledBy='customer'), dict(cancelledBy=None),
                      dict(decidedBy=identifier), dict(closureReason='flood'), dict(status='draft'), dict(paymentStatus='refunded'),
                      dict(refundStatus='unknown'), dict(needsReview='false'), dict(actions=['pay']),
                      dict(actions=['cancel_hold', 'cancel_hold']), dict(totalMinor=1), dict(totalMinor='-1')]:
            invalid = {**entry, **patch}
            self.assertFalse(page.is_valid({'scope': 'history', 'reservations': [invalid]}), patch)
            self.assertFalse(detail.is_valid({'scope': 'history', 'reservation': invalid, 'items': [line]}), patch)
