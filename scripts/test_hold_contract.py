"""A temporary hold is a customer operation scoped to a facility and an existing quote."""
import unittest

from jsonschema import Draft202012Validator, FormatChecker

from validate_openapi import load_contract


class InventoryHoldContractTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.document = load_contract()
        cls.create = cls.document['paths']['/facilities/{facilityID}/inventory-holds']['post']

    def validator(self, schema):
        return Draft202012Validator({'components': self.document['components'], **schema},
                                    format_checker=FormatChecker())

    def test_creation_is_customer_only_and_requires_one_uuid_header_in_addition_to_csrf(self):
        self.assertEqual(self.create['operationId'], 'createInventoryHold')
        self.assertEqual(self.create['security'], [{'CustomerSession': []}])
        fields = self.create['parameters']
        self.assertEqual(len(fields), 4)
        self.assertTrue(all(p['required'] for p in fields))
        self.assertEqual({p['name']: p['in'] for p in fields},
                         {'facilityID': 'path', 'Origin': 'header',
                          'X-Sauna-CSRF': 'header', 'Idempotency-Key': 'header'})
        schemas = {p['name']: p['schema'] for p in fields}
        self.assertEqual(schemas['Origin']['enum'], ['http://localhost:5173'])
        self.assertEqual(schemas['X-Sauna-CSRF'], {'type': 'string', 'minLength': 43, 'maxLength': 43})
        for key in ['Idempotency-Key', 'facilityID']:
            self.assertEqual(schemas[key], {'type': 'string', 'format': 'uuid'})

    def test_only_the_quote_identifier_may_be_submitted(self):
        request = self.create['requestBody']
        self.assertTrue(request['required'])
        validator = self.validator(request['content']['application/json']['schema'])
        valid = {'quoteID': '00000000-0000-4000-8000-000000000001'}
        validator.validate(valid)
        for invalid in ({}, {'quoteID': 'not-a-uuid'}, {'quoteID': 1},
                        {'quoteID': None}, [valid], None):
            self.assertFalse(validator.is_valid(invalid))
        for key in ['facilityID', 'idempotencyKey', 'userID', 'holdID', 'lifetimeSeconds',
                    'expiresAt', 'createdAt', 'items', 'totalMinor', 'resourceID']:
            self.assertFalse(validator.is_valid({**valid, key: '1'}), key)

    def test_success_contains_only_the_scoped_hold_and_utc_deadlines(self):
        responses = self.create['responses']
        self.assertEqual(set(responses), {'200', '400', '401', '403', '404', '409', '413', '429', '503'})
        validator = self.validator(responses['200']['content']['application/json']['schema'])
        valid = {'facilityID': '00000000-0000-4000-8000-000000000001',
                 'quoteID': '00000000-0000-4000-8000-000000000002',
                 'holdID': '00000000-0000-4000-8000-000000000003',
                 'createdAt': '2031-12-31T23:55:50Z', 'expiresAt': '2032-01-01T00:10:50Z'}
        validator.validate(valid)
        for key in valid:
            self.assertFalse(validator.is_valid({k: v for k, v in valid.items() if k != key}))
            self.assertFalse(validator.is_valid({**valid, key: 'invalid'}))
        for timestamp in ['2032-01-01T00:10:50.001Z', '2032-01-01T09:10:50+09:00', '2032-01-01T24:10:50Z']:
            self.assertFalse(validator.is_valid({**valid, 'expiresAt': timestamp}))
        for extra in ['userID', 'resourceID', 'payment', 'session', 'idempotencyKey']:
            self.assertFalse(validator.is_valid({**valid, extra: 'extra'}))

    def test_conflict_only_returns_a_fixed_problem(self):
        problem = self.create['responses']['409']['content']['application/problem+json']['schema']
        validator = self.validator(problem)
        valid = {'type': 'about:blank', 'title': 'Conflict', 'status': 409}
        validator.validate(valid)
        for extra in [{'title': 'Details'}, {'status': 503}, {'detail': 'untrusted'}]:
            self.assertFalse(validator.is_valid({**valid, **extra}))
        self.assertNotIn('409', self.document['paths']['/facilities/{facilityID}/cart-quotes']['post']['responses'])
