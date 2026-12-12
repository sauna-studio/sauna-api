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
